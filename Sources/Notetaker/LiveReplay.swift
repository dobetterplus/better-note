import Foundation
import AVFoundation

/// Plays an already-recorded Meeting's two audio files back through the exact same live
/// text path the app uses during a call, and writes `live-transcript.md` beside the
/// finished `transcript.md` so the two can be compared on real audio.
///
/// This is a checking tool, not part of a Meeting. It only ever writes one new file and
/// never touches the recording, the Transcript, the Summary or the Screen log.
enum LiveReplay {

    static let outputFileName = "live-transcript.md"

    /// How much audio goes over in one go. The same size the microphone tap uses.
    private static let chunkFrames: AVAudioFrameCount = 4096

    struct Outcome: Sendable {
        var wroteTo: URL?
        var problems: [String] = []
        var streams: [String] = []
        var droppedBuffers = 0
        var droppedAsBleed = 0
        var seconds: TimeInterval = 0
    }

    /// - Parameter fastResults: the quicker, slightly rougher finishing the Copilot uses.
    ///   Off by default here, because the point of this tool is to compare like for like
    ///   with the finished Transcript.
    static func run(folder: URL,
                    fastResults: Bool = false,
                    progress: (@Sendable (String) -> Void)? = nil) async -> Outcome {

        var outcome = Outcome()
        let began = Date()

        let payload = (try? Data(contentsOf: folder.appendingPathComponent(MeetingFolder.metadataFileName)))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let startedAt = (payload["startedAt"] as? String)
            .flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()
        let micOffset = payload["micStartOffsetSeconds"] as? Double ?? 0
        let systemOffset = payload["systemStartOffsetSeconds"] as? Double ?? 0
        let duration = payload["durationSeconds"] as? Double ?? 0

        var sources: [(url: URL, speaker: String, label: String, offset: TimeInterval)] = []
        if let micURL = MeetingFolder.micAudioURL(in: folder) {
            sources.append((micURL, NotetakerSettings.speakerName, "Mic stream", micOffset))
        }
        if let systemURL = MeetingFolder.systemAudioURL(in: folder) {
            sources.append((systemURL, "Others", "System stream", systemOffset))
        }
        guard !sources.isEmpty else {
            outcome.problems.append("There is no audio in \(folder.lastPathComponent).")
            return outcome
        }

        let rolling = RollingTranscript()
        let deliver: @Sendable (LiveResult) -> Void = { result in
            Task { await rolling.apply(result) }
        }

        var transcribers: [(LiveTranscriber, (url: URL, speaker: String, label: String, offset: TimeInterval))] = []
        for source in sources {
            let live = LiveTranscriber(speaker: source.speaker,
                                       fastResults: fastResults,
                                       onResult: deliver,
                                       onProblem: { message in progress?(message) })
            live.setClockOffset(source.offset)

            let file: AVAudioFile
            do {
                file = try AVAudioFile(forReading: source.url)
            } catch {
                outcome.problems.append("\(source.label) could not be opened: \(error.localizedDescription)")
                continue
            }
            do {
                try await live.start(sourceFormat: file.processingFormat)
            } catch {
                outcome.problems.append("Live text for the \(source.label) could not start: \(error.localizedDescription)")
                continue
            }
            outcome.streams.append(source.url.lastPathComponent)
            transcribers.append((live, source))
        }
        guard !transcribers.isEmpty else { return outcome }

        // Both streams at once, as fast as the engines will take them.
        await withTaskGroup(of: Void.self) { group in
            for (live, source) in transcribers {
                group.addTask {
                    progress?("Replaying the \(source.label)…")
                    await feed(fileAt: source.url, into: live)
                }
            }
        }

        for (live, _) in transcribers {
            await live.stop()
            outcome.droppedBuffers += live.droppedBufferCount
        }
        // Let the last results land before the transcript is drawn.
        try? await Task.sleep(nanoseconds: 500_000_000)
        await rolling.finish()

        let segments = await rolling.segments()
        outcome.droppedAsBleed = await rolling.droppedAsBleed

        var length = duration
        if length <= 0 {
            length = sources.map { AudioEnergy.duration(ofFileAt: $0.url) + $0.offset }.max() ?? 0
        }

        let markdown = TranscriptWriter.render(segments: segments,
                                               startedAt: startedAt,
                                               duration: length,
                                               fileNames: outcome.streams,
                                               problems: [])
        let destination = folder.appendingPathComponent(outputFileName)
        do {
            try markdown.write(to: destination, atomically: true, encoding: .utf8)
            outcome.wroteTo = destination
        } catch {
            outcome.problems.append("Could not write \(outputFileName): \(error.localizedDescription)")
        }
        outcome.seconds = Date().timeIntervalSince(began)
        return outcome
    }

    /// How much faster than the real call the replay runs. Fast enough to be useful,
    /// slow enough that the queue never runs away — feeding a file as quickly as the disk
    /// allows is what made an early probe swell to 700 MB.
    private static let speedUp: Double = 20

    /// Read the file in tap-sized pieces and hand them over exactly the way a live capture
    /// callback would, at a steady pace.
    private static func feed(fileAt url: URL, into live: LiveTranscriber) async {
        guard let file = try? AVAudioFile(forReading: url) else { return }
        let format = file.processingFormat
        guard format.sampleRate > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else { return }

        let began = Date()
        var fedSeconds: TimeInterval = 0

        while true {
            buffer.frameLength = 0
            do {
                try file.read(into: buffer, frameCount: chunkFrames)
            } catch {
                return
            }
            guard buffer.frameLength > 0 else { return }

            live.feed(buffer)
            if live.hasFailed { return }

            fedSeconds += Double(buffer.frameLength) / format.sampleRate
            let ahead = (fedSeconds / speedUp) - Date().timeIntervalSince(began)
            if ahead > 0.002 {
                try? await Task.sleep(nanoseconds: UInt64(ahead * 1_000_000_000))
            } else {
                await Task.yield()
            }
        }
    }
}
