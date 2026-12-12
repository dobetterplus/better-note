import Foundation
import AVFoundation
import Speech
import CoreMedia

/// One piece of live text from one stream, while the Meeting is still going.
struct LiveResult: Sendable {
    let speaker: String
    /// Finished text, split into pieces exactly the way the after-Stop pass splits it and
    /// already moved onto the shared clock. Only this ever reaches the rolling transcript.
    let finalSegments: [TranscriptSegment]
    /// The rough live guess for this stream. It replaces whatever rough text came before
    /// and is thrown away the moment finished text arrives. Never goes in the transcript.
    let roughText: String?
}

/// Listens to one stream (Mic or System) as it is being recorded and hands back text
/// while the Meeting is still going.
///
/// Everything here is advisory. The recorded audio files and the after-Stop pass are the
/// record; if this fails the Meeting is untouched.
///
/// Three rules, all learned the hard way (see
/// `.scratch/notetaker-v2/research/streaming-on-device-transcription.md`):
///
///  1. **One of these per stream.** Apple's analyzer can only follow one input at a time.
///  2. **One converter per stream, built from the stream's real sample rate**, kept for
///     the whole Meeting. The System stream's tap *reports* 48 kHz while the device
///     actually runs at 44.1 kHz; `SystemStreamRecorder` already works out the true rate,
///     and that is the one to hand in here. Building a fresh converter per buffer brings
///     back the ~9% speed drift the v1 fix removed.
///  3. **Never stamp a start time on a buffer.** Hand-stamping killed a probe run with
///     "audio input timestamp overlaps or precedes prior audio input". Let the engine
///     count the frames itself; its time ranges still line up with real elapsed time.
final class LiveTranscriber: @unchecked Sendable {

    /// How many converted buffers may wait for the engine before the oldest is dropped.
    /// About 20 seconds at 4096 frames. Bounded on purpose: if the engine ever stalls we
    /// would rather lose live audio than grow without limit, because the recorded file is
    /// the record and the live feed is only advice.
    static let queueDepth = 200

    /// `.fastResults` shortens the wait for finished text from about 2.4 s to about 0.8 s.
    /// It is in the macOS 26 SDK on this Mac but is not on Apple's documentation page, so
    /// it is named in exactly one place: if a later SDK drops it, only this line changes
    /// and everything else copes with `nil`.
    private static var fastResultsOption: SpeechTranscriber.ReportingOption? { .fastResults }

    let speaker: String
    private let wantsFastResults: Bool
    private let onResult: @Sendable (LiveResult) -> Void
    private let onProblem: @Sendable (String) -> Void

    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var engineFormat: AVAudioFormat?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var clockOffset: TimeInterval = 0
    private var stopped = false
    private var failed = false
    private var droppedBuffers = 0

    private var analyzer: SpeechAnalyzer?
    private var resultsTask: Task<Void, Never>?

    /// True once this stream's engine has given up. It never comes back for this Meeting.
    var hasFailed: Bool { lock.withLock { failed } }
    /// How many buffers of live audio were thrown away because the engine fell behind.
    var droppedBufferCount: Int { lock.withLock { droppedBuffers } }

    /// - Parameters:
    ///   - speaker: "Chris" for the Mic stream, "Others" for the System stream.
    ///   - fastResults: rough-but-quicker finishing. Good for the copilot, not for the record.
    init(speaker: String,
         fastResults: Bool,
         onResult: @escaping @Sendable (LiveResult) -> Void,
         onProblem: @escaping @Sendable (String) -> Void = { _ in }) {
        self.speaker = speaker
        self.wantsFastResults = fastResults
        self.onResult = onResult
        self.onProblem = onProblem
    }

    /// Seconds between Record being pressed and this stream's first buffer of audio.
    /// Added to every time this stream reports, so both streams share one clock.
    func setClockOffset(_ seconds: TimeInterval) {
        lock.withLock { clockOffset = max(0, seconds) }
    }

    // MARK: - Start

    /// - Parameter sourceFormat: the stream's **real** format. For the System stream that
    ///   is the corrected device rate, never the rate the tap reports.
    func start(sourceFormat: AVAudioFormat, localeIdentifier: String = "en_US") async throws {
        let requested = Locale(identifier: localeIdentifier)
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            throw TranscriptionError.localeUnsupported(localeIdentifier)
        }

        var reporting: Set<SpeechTranscriber.ReportingOption> = [.volatileResults]
        if wantsFastResults, let fast = Self.fastResultsOption {
            reporting.insert(fast)
        }

        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: reporting,
            attributeOptions: [.audioTimeRange]
        )

        try await Self.ensureModelInstalled(for: transcriber, locale: locale)

        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw TranscriptionError.modelUnavailable
        }
        guard let newConverter = AVAudioConverter(from: sourceFormat, to: format) else {
            throw CoreAudioError("Could not prepare live text for the \(speaker) stream.")
        }
        // Match what the after-Stop pass gets for free, so live text and the finished
        // Transcript are reading the same audio: best-quality resampling, and a proper
        // blend of both channels rather than throwing one of them away.
        newConverter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        newConverter.downmix = sourceFormat.channelCount > format.channelCount

        let (stream, newContinuation) = AsyncStream<AnalyzerInput>.makeStream(
            bufferingPolicy: .bufferingNewest(Self.queueDepth)
        )

        let newAnalyzer = SpeechAnalyzer(modules: [transcriber])
        // Warm the engine up so the first words do not take four seconds to appear.
        try? await newAnalyzer.prepareToAnalyze(in: format)

        lock.withLock {
            converter = newConverter
            engineFormat = format
            continuation = newContinuation
            analyzer = newAnalyzer
        }

        let speaker = self.speaker
        let onResult = self.onResult
        let onProblem = self.onProblem
        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self else { return }
                    let offset = self.lock.withLock { self.clockOffset }
                    let text = String(result.text.characters)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }

                    if result.isFinal {
                        // Split the same way the after-Stop pass does, so live text and
                        // the finished Transcript can be compared piece for piece.
                        var pieces = Transcriber.wordTimedPieces(from: result.text).map {
                            TranscriptSegment(speaker: speaker, start: $0.start, end: $0.end, text: $0.text)
                        }
                        if pieces.isEmpty {
                            pieces = [TranscriptSegment(speaker: speaker,
                                                        start: Transcriber.seconds(result.range.start),
                                                        end: Transcriber.seconds(result.range.end),
                                                        text: text)]
                        }
                        onResult(LiveResult(speaker: speaker,
                                            finalSegments: pieces.map { $0.shifted(by: offset) },
                                            roughText: nil))
                    } else {
                        onResult(LiveResult(speaker: speaker, finalSegments: [], roughText: text))
                    }
                }
            } catch {
                // Apple: once the engine throws, that session is finished for good.
                self?.markFailed()
                onProblem("Live text for the \(speaker) stream stopped: \(error.localizedDescription)")
            }
        }

        try await newAnalyzer.start(inputSequence: stream)
    }

    private func markFailed() {
        lock.withLock {
            failed = true
            continuation?.finish()
            continuation = nil
        }
    }

    // MARK: - Feeding

    /// Called straight from the capture callback, right beside the existing file write.
    /// Converts once and hands the audio over. No engine work, no waiting, no throwing.
    ///
    /// Returns `false` only when the engine has fallen behind and this buffer was thrown
    /// away. Live recording ignores that; the replay in `--livetest` slows down instead.
    @discardableResult
    func feed(_ buffer: AVAudioPCMBuffer) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard !stopped, !failed,
              let converter, let format = engineFormat, let continuation,
              buffer.frameLength > 0 else { return true }

        // The converter is built once from the stream's real format. If the hardware
        // changed under us the shapes stop matching, and resampling from the wrong rate
        // is exactly the bug we are avoiding, so skip rather than guess.
        let inputFormat = converter.inputFormat
        guard buffer.format.sampleRate == inputFormat.sampleRate,
              buffer.format.channelCount == inputFormat.channelCount else { return true }

        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1024
        guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return true }

        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: converted, error: &conversionError) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, conversionError == nil, converted.frameLength > 0 else { return true }

        // No start time on purpose — stamping one throws "audio input timestamp overlaps".
        switch continuation.yield(AnalyzerInput(buffer: converted)) {
        case .enqueued:
            return true
        case .dropped:
            droppedBuffers += 1
            return false
        case .terminated:
            return true
        @unknown default:
            return true
        }
    }

    // MARK: - Stop

    /// Finish cleanly and wait for the last words. Safe to call more than once.
    func stop() async {
        let (activeAnalyzer, activeContinuation, alreadyStopped) = lock.withLock {
            let was = stopped
            stopped = true
            let pair = (analyzer, continuation)
            continuation = nil
            return (pair.0, pair.1, was)
        }
        guard !alreadyStopped else { return }

        activeContinuation?.finish()
        if let activeAnalyzer {
            try? await activeAnalyzer.finalizeAndFinishThroughEndOfInput()
        }
        await resultsTask?.value
        lock.withLock {
            analyzer = nil
            converter = nil
            engineFormat = nil
        }
    }

    // MARK: - Model

    /// Same best-effort dance the after-Stop pass does. Both streams speak the same
    /// language, so one reservation covers the pair.
    private static func ensureModelInstalled(for transcriber: SpeechTranscriber,
                                             locale: Locale) async throws {
        _ = try? await AssetInventory.reserve(locale: locale)

        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed:
            return
        case .unsupported:
            throw TranscriptionError.localeUnsupported(locale.identifier)
        default:
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        }
    }
}
