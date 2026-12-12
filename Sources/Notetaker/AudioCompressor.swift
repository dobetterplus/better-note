import Foundation
import AVFoundation

/// Shrinks a finished Meeting's audio.
///
/// The two streams are recorded as raw PCM `.caf` so nothing is thrown away while
/// transcription is still to come — but raw PCM is roughly 700 MB per hour per stream.
/// Once the Transcript (and the Summary) are safely written, each stream is re-encoded
/// to AAC in an `.m4a` container at 64 kbps mono, which is about 1/40th the size and
/// still perfectly clear for meeting speech.
///
/// The raw file is only deleted after the new one has been checked: it exists, it isn't
/// empty, and it is the same length (within a second) as the original. If anything at
/// all goes wrong the `.caf` is kept and the problem is recorded in `meeting.json`.
enum AudioCompressor {

    /// Mono, 64 kbps — plenty for speech, and it keeps an hour-long Meeting around 30 MB.
    static let bitRate = 64_000
    static let ffmpegPath = "/opt/homebrew/bin/ffmpeg"

    /// How far the new file's length may drift from the original before we refuse to
    /// delete the original.
    static let durationTolerance: TimeInterval = 1.0

    // MARK: - Results

    struct StreamOutcome: Sendable {
        /// The file that is on disk now — `mic.m4a` if compression worked, `mic.caf` if not.
        var finalName: String
        /// Size of the `.caf` we started from (0 when there was nothing to compress).
        var rawBytes: Int64
        /// Size of the file that is on disk now.
        var finalBytes: Int64
        var didCompress: Bool
        var problem: String?
    }

    struct Outcome: Sendable {
        var streams: [StreamOutcome] = []
        var problems: [String] = []

        var fileNames: [String] { streams.map(\.finalName) }
        var rawBytes: Int64 { streams.reduce(0) { $0 + $1.rawBytes } }
        var compressedBytes: Int64 { streams.reduce(0) { $0 + $1.finalBytes } }
        var didCompressAnything: Bool { streams.contains { $0.didCompress } }
    }

    // MARK: - The whole job

    /// Compress every stream in a Meeting folder, then bring `meeting.json`,
    /// `transcript.md` and `summary.md` in line with the file names that are now on disk.
    /// Used by the app after a Meeting and by `--compress`.
    @discardableResult
    static func run(folder: URL, progress: (@Sendable (String) -> Void)? = nil) async -> Outcome {
        var outcome = Outcome()

        for pair in MeetingFolder.audioPairs {
            let rawURL = folder.appendingPathComponent(pair.raw)
            let compressedURL = folder.appendingPathComponent(pair.compressed)

            let haveRaw = FileManager.default.fileExists(atPath: rawURL.path)
            let haveCompressed = FileManager.default.fileExists(atPath: compressedURL.path)

            // Nothing recorded for this stream.
            if !haveRaw && !haveCompressed { continue }

            // Already done on an earlier pass.
            if !haveRaw && haveCompressed {
                outcome.streams.append(StreamOutcome(finalName: pair.compressed,
                                                     rawBytes: 0,
                                                     finalBytes: byteSize(compressedURL),
                                                     didCompress: false,
                                                     problem: nil))
                continue
            }

            progress?("Compressing audio…")
            let rawBytes = byteSize(rawURL)
            do {
                try await compress(source: rawURL, destination: compressedURL)
                try FileManager.default.removeItem(at: rawURL)
                outcome.streams.append(StreamOutcome(finalName: pair.compressed,
                                                     rawBytes: rawBytes,
                                                     finalBytes: byteSize(compressedURL),
                                                     didCompress: true,
                                                     problem: nil))
            } catch {
                try? FileManager.default.removeItem(at: compressedURL)
                let message = "\(pair.raw) couldn't be shrunk, so the original audio was kept: "
                    + error.localizedDescription
                outcome.problems.append(message)
                outcome.streams.append(StreamOutcome(finalName: pair.raw,
                                                     rawBytes: rawBytes,
                                                     finalBytes: rawBytes,
                                                     didCompress: false,
                                                     problem: message))
            }
        }

        guard !outcome.streams.isEmpty else { return outcome }

        updateFileReferences(folder: folder, outcome: outcome)
        return outcome
    }

    // MARK: - One stream

    /// Encode one file and prove the result before the caller deletes anything.
    static func compress(source: URL, destination: URL) async throws {
        try? FileManager.default.removeItem(at: destination)

        var nativeProblem: String?
        do {
            try await encodeNatively(source: source, destination: destination)
        } catch {
            nativeProblem = error.localizedDescription
            try? FileManager.default.removeItem(at: destination)
            try encodeWithFFmpeg(source: source, destination: destination)
        }

        // Verify: it's there, it isn't empty, and it's the same length as the original.
        guard FileManager.default.fileExists(atPath: destination.path) else {
            throw CompressionError.failed("the encoder produced no file"
                + (nativeProblem.map { " (\($0))" } ?? ""))
        }
        guard byteSize(destination) > 0 else {
            throw CompressionError.failed("the encoder produced an empty file")
        }

        let sourceDuration = AudioEnergy.duration(ofFileAt: source)
        let destinationDuration = AudioEnergy.duration(ofFileAt: destination)
        guard destinationDuration > 0,
              abs(destinationDuration - sourceDuration) <= durationTolerance else {
            throw CompressionError.failed(String(
                format: "the shrunk audio is %.1fs long but the original is %.1fs",
                destinationDuration, sourceDuration))
        }
    }

    enum CompressionError: LocalizedError {
        case failed(String)
        var errorDescription: String? {
            switch self {
            case .failed(let reason): return reason
            }
        }
    }

    // MARK: - Native encoder (AVAssetReader → AVAssetWriter, AAC mono)

    private static func encodeNatively(source: URL, destination: URL) async throws {
        let asset = AVURLAsset(url: source)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else {
            throw CompressionError.failed("no audio track in \(source.lastPathComponent)")
        }

        // Keep the original sample rate — only the channel count and the bit rate change.
        let sampleRate = (try? AVAudioFile(forReading: source).fileFormat.sampleRate) ?? 48_000

        let reader = try AVAssetReader(asset: asset)
        let pcmSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        // The audio-mix output is the one that will downmix stereo to mono for us.
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: pcmSettings)
        guard reader.canAdd(output) else {
            throw CompressionError.failed("this Mac wouldn't read \(source.lastPathComponent) as mono")
        }
        reader.add(output)

        let writer = try AVAssetWriter(outputURL: destination, fileType: .m4a)
        let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: sampleRate,
            AVEncoderBitRateKey: bitRate
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else {
            throw CompressionError.failed("this Mac wouldn't encode AAC at \(bitRate / 1000) kbps")
        }
        writer.add(input)

        guard reader.startReading() else {
            throw CompressionError.failed(reader.error?.localizedDescription ?? "couldn't read the audio")
        }
        guard writer.startWriting() else {
            throw CompressionError.failed(writer.error?.localizedDescription ?? "couldn't start writing")
        }
        writer.startSession(atSourceTime: .zero)

        // AVFoundation's reader/writer objects aren't Sendable, but only this one
        // background queue ever touches them.
        let pump = EncodePump(reader: reader, output: output, input: input)
        let queue = DispatchQueue(label: "com.chriscordon.notetaker.compress")
        let gate = ContinuationGate()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            gate.arm(continuation)
            pump.start(on: queue) { gate.open() }
        }

        await writer.finishWriting()

        if reader.status == .failed {
            throw CompressionError.failed(reader.error?.localizedDescription ?? "reading the audio failed")
        }
        guard writer.status == .completed else {
            throw CompressionError.failed(writer.error?.localizedDescription ?? "writing the audio failed")
        }
    }

    // MARK: - Fallback encoder

    private static func encodeWithFFmpeg(source: URL, destination: URL) throws {
        guard FileManager.default.isExecutableFile(atPath: ffmpegPath) else {
            throw CompressionError.failed("the built-in encoder failed and ffmpeg isn't installed")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpegPath)
        process.arguments = ["-y", "-loglevel", "error",
                             "-i", source.path,
                             "-ac", "1", "-c:a", "aac", "-b:a", "\(bitRate / 1000)k",
                             destination.path]
        let errorPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe
        try process.run()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = String(data: errorData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw CompressionError.failed("ffmpeg exited \(process.terminationStatus) \(text)")
        }
    }

    // MARK: - Keeping the written files honest

    /// Point `meeting.json`, `transcript.md` and `summary.md` at the files that are
    /// actually on disk now, and record what the shrinking saved.
    static func updateFileReferences(folder: URL, outcome: Outcome) {
        var extras: [String: Any] = ["files": outcome.fileNames]
        if outcome.rawBytes > 0 {
            extras["audioRawBytes"] = outcome.rawBytes
            extras["audioCompressedBytes"] = outcome.compressedBytes
        }
        if !outcome.problems.isEmpty {
            let metadataURL = folder.appendingPathComponent(MeetingFolder.metadataFileName)
            var existing: [String] = []
            if let data = try? Data(contentsOf: metadataURL),
               let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                existing = (payload["problems"] as? [String]) ?? []
            }
            extras["problems"] = existing + outcome.problems.filter { !existing.contains($0) }
        }
        MeetingMetadata.patch(at: folder.appendingPathComponent(MeetingFolder.metadataFileName),
                              with: extras)

        let names = outcome.fileNames.joined(separator: ", ")
        rewriteLine(in: folder.appendingPathComponent(MeetingFolder.transcriptFileName),
                    afterMarker: "· Files: ", replacement: names)
        rewriteLine(in: folder.appendingPathComponent(Summarizer.summaryFileName),
                    afterMarker: "· Audio: ", replacement: names)
    }

    /// Replace the value after `marker` on the line that contains it — used for the
    /// one-line "Files:" / "Audio:" footers. The value ends at the next " · " so whatever
    /// follows it on the same line (" · Screen log: screen-log.md") is kept.
    static func rewriteLine(in url: URL, afterMarker marker: String, replacement: String) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        var changed = false
        let lines = text.components(separatedBy: "\n").map { line -> String in
            guard let range = line.range(of: marker) else { return line }
            changed = true
            let rest = line[range.upperBound...]
            let tail = rest.range(of: " · ").map { String(rest[$0.lowerBound...]) } ?? ""
            return String(line[line.startIndex..<range.upperBound]) + replacement + tail
        }
        guard changed else { return }
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Small helpers

    static func byteSize(_ url: URL) -> Int64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return 0 }
        return size.int64Value
    }

    /// "4.7 MB" — for the command line and the status line.
    static func humanBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

/// Feeds sample buffers from the reader into the writer. AVFoundation's reader and writer
/// objects aren't `Sendable`, so they live in here and are only ever touched from the one
/// serial queue the pump is started on.
private final class EncodePump: @unchecked Sendable {
    private let reader: AVAssetReader
    private let output: AVAssetReaderOutput
    private let input: AVAssetWriterInput

    init(reader: AVAssetReader, output: AVAssetReaderOutput, input: AVAssetWriterInput) {
        self.reader = reader
        self.output = output
        self.input = input
    }

    /// Calls `whenDone` once, when the last buffer has been handed over (or a write failed).
    func start(on queue: DispatchQueue, whenDone: @escaping @Sendable () -> Void) {
        input.requestMediaDataWhenReady(on: queue) { [self] in
            while input.isReadyForMoreMediaData {
                guard let buffer = output.copyNextSampleBuffer() else {
                    input.markAsFinished()
                    whenDone()
                    return
                }
                if !input.append(buffer) {
                    reader.cancelReading()
                    input.markAsFinished()
                    whenDone()
                    return
                }
            }
        }
    }
}

/// Resumes a continuation exactly once, however many times the writer's pull block runs.
private final class ContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false

    func arm(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if opened {
            lock.unlock()
            continuation.resume()
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func open() {
        lock.lock()
        guard !opened else { lock.unlock(); return }
        opened = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }
}
