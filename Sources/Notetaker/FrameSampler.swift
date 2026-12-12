import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Decides which of the still pictures coming off the Screen capture are worth keeping as
/// Frames, and writes the keepers into `frames/HHMMSS.jpg` in the Meeting folder.
///
/// The picture arrives roughly every ten seconds. Most of them are the same screen with the
/// pointer in a different place, so nearly all of them are thrown away. A picture is kept
/// only when it is clearly different from every Frame kept in the last five minutes, judged
/// two ways at once (both have to agree, which is what stops a moving pointer or a typing
/// caret from being mistaken for a new screen):
///
///   1. a 256-bit "shape fingerprint" taken off a 17 by 16 grey grid — at least 20 of the
///      256 bits have to differ;
///   2. a brightness comparison on a 64 by 36 grid — at least 6 in every 100 squares have
///      to have changed.
///
/// Those numbers come from the measurements in
/// `.scratch/notetaker-v2/research/frame-sampling-and-claude-description.md`: a moving
/// pointer scores 3 and 0.0009, a live terminal printing text scores 16 and 0.055, a dialog
/// opening scores 32 and 0.105, a whole new screen scores 90-plus and 0.80.
///
/// On top of that, two hard limits keep a scrolling demo from filling the disk: at least
/// twenty seconds between kept Frames, and never more than two hundred Frames in one
/// Meeting.
///
/// All of the work happens on this object's own queue, so the Screen capture and the audio
/// never wait on it. The whole check takes well under a millisecond.
final class FrameSampler: @unchecked Sendable {

    /// How different the shape fingerprint has to be, out of 256.
    static let shapeThreshold = 20
    /// How much of the 64 by 36 grid has to have changed, as a fraction.
    static let brightnessThreshold = 0.06
    /// How much a single square has to move, out of 255, to count as changed.
    static let squareThreshold = 12
    /// The shortest gap allowed between two kept Frames.
    static let minimumGap: TimeInterval = 20
    /// How far back a new picture is compared against Frames already kept.
    static let comparisonWindow: TimeInterval = 300
    /// The most Frames one Meeting will ever keep.
    static let maximumFrames = 200
    /// The long edge of the saved picture, in pixels. The Screen capture now hands over a
    /// picture at up to 2560 px, so a Frame is saved at the same size rather than being
    /// shrunk to 1568: on a 5120x2880 display the old size made small on-screen text
    /// unreadable.
    ///
    /// Deliberate trade-off: at 2560 px and quality 0.75 a Frame runs well past Claude
    /// Code's 500 KB threshold, above which the Read tool re-encodes the JPEG at reduced
    /// quality (see the research file). One extra re-encode of an already-sharp picture
    /// still reads better than the doubly-shrunk 1568 px version did, so this is accepted.
    static let longEdge = 2560
    /// JPEG quality of the saved picture.
    static let quality = 0.75

    private static let hashColumns = 17
    private static let hashRows = 16
    private static let gridColumns = 64
    private static let gridRows = 36

    private struct KeptFrame {
        let takenAt: Date
        let fingerprint: [UInt64]
        let grid: [UInt8]
    }

    private let folder: URL
    private let startedAt: Date
    private let queue = DispatchQueue(label: "com.chriscordon.notetaker.framesampler",
                                       qos: .utility)

    private var recent: [KeptFrame] = []
    private var lastKeptAt: Date?
    private var atCap = false

    private let countLock = NSLock()
    private var savedCount = 0

    /// How many Frames have been kept so far. Safe to read from anywhere.
    var framesKept: Int {
        countLock.lock(); defer { countLock.unlock() }
        return savedCount
    }

    /// - Parameters:
    ///   - folder: the Meeting folder. `frames/` is only created once there is something
    ///     to put in it, so a Meeting with no Screen capture never grows the folder.
    ///   - startedAt: the moment Record was pressed, so Frame names line up with the
    ///     timestamps in `transcript.md`.
    init(folder: URL, startedAt: Date) {
        self.folder = folder
        self.startedAt = startedAt
    }

    /// Hand one still picture in. Returns immediately; the work happens on our own queue.
    func consider(_ image: CGImage, at date: Date) {
        queue.async { [weak self] in
            self?.examine(image, at: date)
        }
    }

    /// Wait until every picture already handed in has been judged and saved, so the
    /// Screen log never starts on a half-written `frames/` folder.
    func drain() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { done.resume() }
        }
    }

    // MARK: - The decision

    private func examine(_ image: CGImage, at date: Date) {
        guard !atCap else { return }

        // Too soon after the last keeper: a scrolling page would otherwise hand us one
        // every ten seconds all call long.
        if let lastKeptAt, date.timeIntervalSince(lastKeptAt) < Self.minimumGap { return }

        guard let grid = Self.greyGrid(image, columns: Self.gridColumns, rows: Self.gridRows),
              let hashGrid = Self.greyGrid(image, columns: Self.hashColumns, rows: Self.hashRows)
        else { return }
        let fingerprint = Self.fingerprint(from: hashGrid,
                                            columns: Self.hashColumns,
                                            rows: Self.hashRows)

        // Only compare against what was on screen recently, so tabbing back to a screen
        // logged half an hour ago still counts as new.
        recent.removeAll { date.timeIntervalSince($0.takenAt) > Self.comparisonWindow }

        for earlier in recent {
            let shapeMoved = Self.difference(fingerprint, earlier.fingerprint)
            guard shapeMoved >= Self.shapeThreshold else { return }
            let brightnessMoved = Self.changedFraction(grid, earlier.grid)
            guard brightnessMoved >= Self.brightnessThreshold else { return }
        }

        let elapsed = max(0, date.timeIntervalSince(startedAt))
        guard save(image, elapsed: elapsed) else { return }

        recent.append(KeptFrame(takenAt: date, fingerprint: fingerprint, grid: grid))
        lastKeptAt = date

        countLock.lock()
        savedCount += 1
        atCap = savedCount >= Self.maximumFrames
        countLock.unlock()
    }

    // MARK: - Writing the picture

    private func save(_ image: CGImage, elapsed: TimeInterval) -> Bool {
        let directory = folder.appendingPathComponent(MeetingFolder.framesDirectoryName,
                                                      isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return false
        }

        let url = directory.appendingPathComponent(FrameSampler.fileName(forElapsed: elapsed))
        guard let smaller = Self.resized(image, longEdge: Self.longEdge),
              let destination = CGImageDestinationCreateWithURL(
                    url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return false }

        CGImageDestinationAddImage(destination, smaller, [
            kCGImageDestinationLossyCompressionQuality: Self.quality
        ] as CFDictionary)
        return CGImageDestinationFinalize(destination)
    }

    /// `001405.jpg` — hours, minutes and seconds since Record was pressed.
    static func fileName(forElapsed elapsed: TimeInterval) -> String {
        "\(stamp(forElapsed: elapsed)).jpg"
    }

    /// `001405` — the naming used by the Frame files and read back by the Screen log.
    static func stamp(forElapsed elapsed: TimeInterval) -> String {
        let total = Int(elapsed.rounded(.down))
        return String(format: "%02d%02d%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    /// Turn `001405` back into seconds, so a Frame on disk can be put on the transcript's clock.
    static func elapsed(fromStamp stamp: String) -> TimeInterval? {
        let digits = stamp.prefix(6)
        guard digits.count == 6, digits.allSatisfy({ $0.isNumber }),
              let value = Int(digits) else { return nil }
        let hours = value / 10000
        let minutes = (value / 100) % 100
        let seconds = value % 100
        return TimeInterval(hours * 3600 + minutes * 60 + seconds)
    }

    // MARK: - The two cheap tests

    /// Draw the picture into a tiny grey grid. One `CGContext` draw, no other frameworks.
    static func greyGrid(_ image: CGImage, columns: Int, rows: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: columns * rows)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress,
                  let context = CGContext(data: base,
                                          width: columns,
                                          height: rows,
                                          bitsPerComponent: 8,
                                          bytesPerRow: columns,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: columns, height: rows))
            return true
        }
        return drawn ? pixels : nil
    }

    /// The 256-bit shape fingerprint: one bit per "is this square darker than the one to
    /// its right", off a 17 by 16 grid.
    static func fingerprint(from grid: [UInt8], columns: Int, rows: Int) -> [UInt64] {
        var bits = [UInt64](repeating: 0, count: 4)
        var index = 0
        for row in 0..<rows {
            for column in 0..<(columns - 1) {
                let left = grid[row * columns + column]
                let right = grid[row * columns + column + 1]
                if left > right {
                    bits[index / 64] |= (UInt64(1) << UInt64(index % 64))
                }
                index += 1
            }
        }
        return bits
    }

    /// How many of the 256 bits disagree.
    static func difference(_ first: [UInt64], _ second: [UInt64]) -> Int {
        var total = 0
        for index in 0..<min(first.count, second.count) {
            total += (first[index] ^ second[index]).nonzeroBitCount
        }
        return total
    }

    /// The share of the 64 by 36 grid whose brightness moved meaningfully.
    static func changedFraction(_ first: [UInt8], _ second: [UInt8]) -> Double {
        guard first.count == second.count, !first.isEmpty else { return 1 }
        var changed = 0
        for index in 0..<first.count {
            let gap = Int(first[index]) - Int(second[index])
            if abs(gap) > squareThreshold { changed += 1 }
        }
        return Double(changed) / Double(first.count)
    }

    // MARK: - Shrinking for the file

    /// Redraw at the size that reads best for Claude without being compressed twice.
    static func resized(_ image: CGImage, longEdge: Int) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }

        let scale = min(1.0, Double(longEdge) / Double(max(width, height)))
        let targetWidth = max(1, Int((Double(width) * scale).rounded()))
        let targetHeight = max(1, Int((Double(height) * scale).rounded()))
        if targetWidth == width && targetHeight == height { return image }

        guard let context = CGContext(data: nil,
                                      width: targetWidth,
                                      height: targetHeight,
                                      bitsPerComponent: 8,
                                      bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return context.makeImage()
    }
}
