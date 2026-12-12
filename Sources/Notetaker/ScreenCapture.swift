import AVFoundation
import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// Watches one window (or one whole screen) while a Meeting runs — the Screen capture.
///
/// One `SCStream` does both jobs, so macOS only ever asks for permission once and only one
/// capture is running:
///
///   1. it hands back a still picture roughly every ten seconds through `onFrame`;
///   2. it writes `video.mp4` into the Meeting folder, but only when Chris asked for a Video.
///
/// Settings come from the capture research (1920x1080, 5 frames a second, H.264 held to
/// 1.5 Mbps, a keyframe every ten seconds): about 220 MB an hour, and readable text.
///
/// **Extension point for the Frame sampler (feature B).** Set `onFrame` before `start`.
/// It is called on a background queue with a `CGImage` of what was on screen and the
/// wall-clock moment it was taken. Feature B does the change detection and writes the kept
/// Frames to `frames/HHMMSS.jpg` from there. Keep the work off this queue — anything slow
/// inside `onFrame` starves the encoder and the Video starts dropping frames. Nothing in
/// this file writes Frames or the Screen log entries themselves; that is feature B's job.
///
/// The audio side of the Meeting never depends on any of this. Every failure here is
/// reported and swallowed, and `MeetingRecorder` keeps recording audio regardless.
final class ScreenCapture: NSObject, @unchecked Sendable {

    /// How often a still picture is handed to `onFrame`, in seconds.
    static let frameInterval: TimeInterval = 10

    /// What `video.mp4` is written at. The stream itself is captured larger (see
    /// `captureSize`) and AVAssetWriter scales the pixel buffers down to these dimensions.
    private static let videoWidth = 1920
    private static let videoHeight = 1080
    private static let framesPerSecond = 5

    /// The most pixels the stream is asked for on its long edge. Chris's display is
    /// 5120x2880, so asking for 1920x1080 shrank a window by more than three times and the
    /// Frames came out unreadable. Capturing at the source's real pixel size (points times
    /// `pointPixelScale`), held to 2560 on the long edge, keeps small text legible in the
    /// Frames while the Video is still written at 1920x1080.
    private static let captureLongEdge = 2560

    /// A still picture of what was on screen, and when it was taken. Called on
    /// `sampleQueue`, roughly every ten seconds. This is where feature B plugs in.
    var onFrame: ((CGImage, Date) -> Void)?

    /// Called when the capture stopped on its own — almost always because the window
    /// being watched was closed. The Meeting's audio is untouched.
    var onStopped: ((Error) -> Void)?

    private let sampleQueue = DispatchQueue(label: "com.chriscordon.notetaker.screencapture",
                                            qos: .userInitiated)
    private let imageQueue = DispatchQueue(label: "com.chriscordon.notetaker.screenframes",
                                           qos: .utility)
    private let imageContext = CIContext(options: [.useSoftwareRenderer: false])

    private let lock = NSLock()
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var writerInput: AVAssetWriterInput?
    private var sessionStarted = false
    private var lastFrameHandedBack: Date?
    private var isFinishing = false

    /// Whether frames are flowing right now.
    private(set) var isRunning = false

    // MARK: - Permission

    /// True when macOS has already allowed Notetaker to see the screen. Asks nothing.
    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// Ask macOS for permission. The first grant only takes effect after Notetaker is
    /// quit and reopened, so treat a `false` here as "not yet".
    @discardableResult
    static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    /// Opens System Settings at Privacy & Security, Screen & System Audio Recording.
    static func openScreenRecordingSettings() {
        let link = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        if let url = URL(string: link) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Start and stop

    /// Start watching whatever `filter` points at. Pass `videoURL` only when Chris asked
    /// for a Video; with `nil` the stream still runs, for the Frames, but writes no file.
    func start(filter: SCContentFilter, videoURL: URL?) async throws {
        let configuration = SCStreamConfiguration()
        let capture = Self.captureSize(for: filter)
        configuration.width = capture.width
        configuration.height = capture.height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: Int32(Self.framesPerSecond))
        configuration.scalesToFit = true
        configuration.preservesAspectRatio = true
        configuration.captureResolution = .best
        configuration.showsCursor = true
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.queueDepth = 8
        // The Mic stream and the System stream stay entirely on the audio side of the app.
        configuration.capturesAudio = false

        if let videoURL {
            try? FileManager.default.removeItem(at: videoURL)
            let newWriter = try AVAssetWriter(outputURL: videoURL, fileType: .mp4)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: Self.videoWidth,
                AVVideoHeightKey: Self.videoHeight,
                // The stream hands back buffers larger than 1920x1080; AVAssetWriter scales
                // them to the dimensions above. Verified in the SDK header
                // (AVAssetWriterInput.h): scaling is only unsupported for high bit depth
                // pixel formats, and this stream is plain 8-bit 32BGRA. The bitrate cap
                // below applies to the encoder's output, so it is unaffected.
                AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 1_500_000,
                    AVVideoMaxKeyFrameIntervalKey: Self.framesPerSecond * 10,
                    AVVideoExpectedSourceFrameRateKey: Self.framesPerSecond,
                    AVVideoAllowFrameReorderingKey: false,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
                ]
            ])
            input.expectsMediaDataInRealTime = true
            newWriter.add(input)
            // Write the movie in ten-second pieces, so a crash or a forced quit leaves a
            // `video.mp4` that still plays up to the last piece instead of an unreadable file.
            newWriter.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
            lock.withLock {
                writer = newWriter
                writerInput = input
                sessionStarted = false
            }
        }

        let newStream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try await newStream.startCapture()

        lock.withLock {
            stream = newStream
            isFinishing = false
            lastFrameHandedBack = nil
        }
        isRunning = true
    }

    /// The pixel size to ask the stream for: the source's real pixel size, held to
    /// `captureLongEdge` on the long edge and kept in proportion. Falls back to the Video
    /// size if the filter cannot say how big it is.
    static func captureSize(for filter: SCContentFilter) -> (width: Int, height: Int) {
        let rect = filter.contentRect
        let scale = Double(filter.pointPixelScale)
        let nativeWidth = rect.width * (scale > 0 ? scale : 1)
        let nativeHeight = rect.height * (scale > 0 ? scale : 1)
        guard nativeWidth >= 1, nativeHeight >= 1 else {
            return (videoWidth, videoHeight)
        }

        let shrink = min(1.0, Double(captureLongEdge) / max(nativeWidth, nativeHeight))
        // H.264 wants even numbers, and so does the 4:2:0 downsampling underneath it.
        let width = max(2, Int((nativeWidth * shrink).rounded()) & ~1)
        let height = max(2, Int((nativeHeight * shrink).rounded()) & ~1)
        return (width, height)
    }

    /// Swap in a different window or screen without touching the Video file. Used by the
    /// "Pick the window again" button while a capture is still alive.
    func updateFilter(_ filter: SCContentFilter) async throws {
        guard let live = lock.withLock({ stream }) else {
            throw ScreenCaptureError("The screen capture is no longer running.")
        }
        try await live.updateContentFilter(filter)
    }

    /// Stop cleanly and finish the Video file. Safe to call twice. When it returns, the
    /// Video is complete and every still picture has been handed to `onFrame`.
    func stop() async {
        let live: SCStream? = lock.withLock {
            if isFinishing { return nil }
            isFinishing = true
            let existing = stream
            stream = nil
            return existing
        }
        isRunning = false
        if let live {
            try? await live.stopCapture()
        }
        await finishVideoFile()
        // Let any picture already on its way reach the Frame sampler.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            imageQueue.async { done.resume() }
        }
    }

    /// Every writer call happens on `sampleQueue`, the same queue frames are appended on,
    /// so the file can never be finished while a frame is half-way in.
    private func finishVideoFile() async {
        let taken: (AVAssetWriter, AVAssetWriterInput?)? = await withCheckedContinuation { done in
            sampleQueue.async { [self] in
                let values: (AVAssetWriter, AVAssetWriterInput?)? = lock.withLock {
                    guard let writer = self.writer else { return nil }
                    let values = (writer, writerInput)
                    writerInput = nil
                    self.writer = nil
                    sessionStarted = false
                    return values
                }
                guard let (writer, input) = values else {
                    done.resume(returning: nil)
                    return
                }
                guard writer.status == .writing else {
                    // Never started (no frame ever arrived) or already failed.
                    if writer.status == .unknown { writer.cancelWriting() }
                    done.resume(returning: nil)
                    return
                }
                input?.markAsFinished()
                done.resume(returning: (writer, input))
            }
        }
        guard let (writer, _) = taken else { return }
        await writer.finishWriting()
    }
}

// MARK: - Frames coming off the stream

extension ScreenCapture: SCStreamOutput {

    func stream(_ stream: SCStream,
                didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }

        // Only buffers marked "complete" carry new pixels; idle and blank ones do not.
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
                    sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int,
              status == SCFrameStatus.complete.rawValue,
              let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        appendToVideo(sampleBuffer)
        handBackFrameIfDue(pixels)
    }

    private func appendToVideo(_ sampleBuffer: CMSampleBuffer) {
        let (writer, input): (AVAssetWriter?, AVAssetWriterInput?) = lock.withLock {
            guard !isFinishing else { return (nil, nil) }
            return (self.writer, writerInput)
        }
        guard let writer, let input else { return }

        // Runs on `sampleQueue`, like every other writer call.
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let needsSession = lock.withLock { !sessionStarted }
        if needsSession {
            guard writer.startWriting() else {
                NSLog("Notetaker: the Video could not start: %@",
                      writer.error?.localizedDescription ?? "unknown")
                lock.withLock {
                    if self.writer === writer {
                        self.writer = nil
                        writerInput = nil
                    }
                }
                return
            }
            writer.startSession(atSourceTime: time)
            lock.withLock { sessionStarted = true }
        }
        guard writer.status == .writing, input.isReadyForMoreMediaData else { return }
        input.append(sampleBuffer)
    }

    /// Hand one still picture to the Frame sampler every `frameInterval` seconds.
    private func handBackFrameIfDue(_ pixels: CVPixelBuffer) {
        guard onFrame != nil else { return }
        let now = Date()
        let isDue: Bool = lock.withLock {
            if let last = lastFrameHandedBack, now.timeIntervalSince(last) < Self.frameInterval {
                return false
            }
            lastFrameHandedBack = now
            return true
        }
        guard isDue else { return }

        // The picture is made on its own queue so the encoder never waits on it.
        imageQueue.async { [weak self] in
            guard let self, let handler = self.onFrame else { return }
            let image = CIImage(cvPixelBuffer: pixels)
            guard let cgImage = self.imageContext.createCGImage(image, from: image.extent) else { return }
            handler(cgImage, now)
        }
    }
}

// MARK: - The stream stopping on its own

extension ScreenCapture: SCStreamDelegate {

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock {
            if self.stream === stream { self.stream = nil }
        }
        isRunning = false
        Task { [weak self] in
            guard let self else { return }
            await self.finishVideoFile()
            self.lock.withLock { self.isFinishing = false }
            self.onStopped?(error)
        }
    }
}

struct ScreenCaptureError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Naming what is being watched

extension ScreenCapture {

    /// A plain-English name for whatever the picker handed back, for the
    /// "Capturing screen: …" line and for `screen-log.md`.
    static func sourceName(for filter: SCContentFilter) -> String {
        switch filter.style {
        case .window:
            if let window = filter.includedWindows.first {
                let app = window.owningApplication?.applicationName
                let title = window.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                switch (app, title) {
                case let (app?, title?) where !title.isEmpty: return "\(app): \(title)"
                case let (app?, _): return app
                case let (_, title?) where !title.isEmpty: return title
                default: break
                }
            }
            return "one window"
        case .display:
            if let display = filter.includedDisplays.first {
                return "the whole screen (\(display.width) by \(display.height))"
            }
            return "the whole screen"
        case .application:
            if let app = filter.includedApplications.first {
                return "everything from \(app.applicationName)"
            }
            return "one app"
        default:
            return "the screen"
        }
    }
}

// MARK: - The Screen log

/// `screen-log.md` in the Meeting folder: the written account of what was on screen.
/// Feature A only ever writes the "capture stopped" note; feature B writes the entries
/// built from the Frames after Stop.
enum ScreenLog {

    /// Append one line, creating the file with a heading the first time.
    static func append(_ line: String, to folder: URL) {
        let url = folder.appendingPathComponent(MeetingFolder.screenLogFileName)
        var text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        if text.isEmpty {
            text = "# Screen log\n\n"
        } else if !text.hasSuffix("\n") {
            text += "\n"
        }
        text += line + "\n"
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// `HH:MM:SS` on the wall clock, which is how the stopped-capture note is stamped.
    static func wallClock(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }
}
