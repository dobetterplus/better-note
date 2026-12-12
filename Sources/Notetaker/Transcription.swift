import Foundation
import AVFoundation
import Speech
import CoreMedia

/// One piece of spoken text with the time it started, and which stream it came from.
struct TranscriptSegment: Sendable {
    let speaker: String       // your name (Mic stream) or "Others" (System stream)
    let start: TimeInterval
    let end: TimeInterval
    let text: String

    /// Move this segment onto the shared clock (seconds since Record was pressed) by
    /// adding the offset between the press and this stream's first buffer of audio.
    func shifted(by offset: TimeInterval) -> TranscriptSegment {
        guard offset != 0 else { return self }
        return TranscriptSegment(speaker: speaker,
                                 start: max(0, start + offset),
                                 end: max(0, end + offset),
                                 text: text)
    }
}

enum TranscriptionError: LocalizedError {
    case localeUnsupported(String)
    case modelUnavailable
    case timedOut(Int)

    var errorDescription: String? {
        switch self {
        case .localeUnsupported(let identifier):
            return "This Mac's on-device speech model doesn't support \(identifier)."
        case .modelUnavailable:
            return "The on-device speech model could not be installed."
        case .timedOut(let seconds):
            return "Transcription gave up after \(seconds)s (the audio is still saved)."
        }
    }
}

/// Transcribes a finished audio file with Apple's on-device engine
/// (macOS 26 `SpeechAnalyzer` + `SpeechTranscriber`). Nothing leaves the Mac.
enum Transcriber {

    static let engineName = "Apple SpeechAnalyzer (on-device)"

    static func transcribe(fileURL: URL,
                           speaker: String,
                           localeIdentifier: String = "en_US") async throws -> [TranscriptSegment] {

        let requested = Locale(identifier: localeIdentifier)
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            throw TranscriptionError.localeUnsupported(localeIdentifier)
        }

        // Final results only, with time ranges so we can build one merged timeline.
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )

        try await ensureModelInstalled(for: transcriber, locale: locale)

        let audioFile = try AVAudioFile(forReading: fileURL)
        let fileSeconds = audioFile.processingFormat.sampleRate > 0
            ? Double(audioFile.length) / audioFile.processingFormat.sampleRate : 0
        // Nothing (or next to nothing) was recorded on this stream — don't spin on it.
        guard fileSeconds >= 0.5 else { return [] }

        let analyzer = SpeechAnalyzer(modules: [transcriber])

        // Collect results while the analyzer chews through the file.
        let collector = Task { () -> [TranscriptSegment] in
            var segments: [TranscriptSegment] = []
            for try await result in transcriber.results {
                let text = String(result.text.characters)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }

                // Prefer per-word timing: a result's overall range can include leading
                // silence, which mis-orders short interjections against the other stream.
                // Split into pieces wherever the words pause for a while.
                let pieces = wordTimedPieces(from: result.text)
                if pieces.isEmpty {
                    segments.append(TranscriptSegment(speaker: speaker,
                                                      start: seconds(result.range.start),
                                                      end: seconds(result.range.end),
                                                      text: text))
                } else {
                    for piece in pieces {
                        segments.append(TranscriptSegment(speaker: speaker,
                                                          start: piece.start,
                                                          end: piece.end,
                                                          text: piece.text))
                    }
                }
            }
            return segments
        }

        // Never hang: allow generous time (3x real-time, at least 2 min), then give up cleanly.
        let timeoutSeconds = max(120, fileSeconds * 3)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    _ = try await analyzer.analyzeSequence(from: audioFile)
                    try await analyzer.finalizeAndFinishThroughEndOfInput()
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    throw TranscriptionError.timedOut(Int(timeoutSeconds))
                }
                try await group.next()
                group.cancelAll()
            }
        } catch {
            collector.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }

        return try await collector.value
    }

    /// The language model is downloaded once by the system and shared with every app.
    private static func ensureModelInstalled(for transcriber: SpeechTranscriber,
                                             locale: Locale) async throws {
        // Reserving the locale is best-effort; it can fail if the reservation limit is hit.
        _ = try? await AssetInventory.reserve(locale: locale)

        let status = await AssetInventory.status(forModules: [transcriber])
        switch status {
        case .installed:
            return
        case .unsupported:
            throw TranscriptionError.localeUnsupported(locale.identifier)
        case .supported, .downloading:
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        @unknown default:
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        }
    }

    /// A pause between words longer than this starts a new piece.
    static let splitGapSeconds: TimeInterval = 0.8

    struct TimedPiece { var start: TimeInterval; var end: TimeInterval; var text: String }

    /// Walk the attributed text's runs, using each run's audio time range where present.
    static func wordTimedPieces(from attributed: AttributedString) -> [TimedPiece] {
        var pieces: [TimedPiece] = []
        var current: TimedPiece?
        var lastEnd: TimeInterval = 0
        var sawAnyRange = false

        for run in attributed.runs {
            let runText = String(attributed[run.range].characters)
            guard let range = run.audioTimeRange else {
                // Untimed run (punctuation/whitespace): glue onto the current piece.
                if current != nil { current!.text += runText }
                continue
            }
            sawAnyRange = true
            let start = seconds(range.start)
            let end = seconds(range.end)
            if var piece = current, start - lastEnd <= splitGapSeconds {
                piece.text += runText
                piece.end = max(piece.end, end)
                current = piece
            } else {
                if let piece = current { pieces.append(piece) }
                current = TimedPiece(start: start, end: end, text: runText)
            }
            lastEnd = end
        }
        if let piece = current { pieces.append(piece) }
        guard sawAnyRange else { return [] }
        return pieces
            .map { TimedPiece(start: $0.start, end: $0.end,
                              text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.text.isEmpty }
    }

    static func seconds(_ time: CMTime) -> TimeInterval {
        let value = CMTimeGetSeconds(time)
        return value.isFinite ? max(0, value) : 0
    }
}
