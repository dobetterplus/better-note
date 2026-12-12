import Foundation

/// Everything that happens to a Meeting folder after the audio stops: transcribe both
/// streams, put them on one clock, filter the speaker bleed, and write `transcript.md`
/// and `segments.json`.
///
/// Shared by the app and by `--reprocess`, so what the command line does and what the
/// app does can never drift apart.
enum MeetingProcessor {

    struct Outcome: Sendable {
        var segments: [TranscriptSegment] = []
        var decisions: [SegmentDecision] = []
        var droppedText = 0
        var droppedEnergy = 0
        var fileNames: [String] = []
        var timings: [String: Double] = [:]
        var problems: [String] = []
    }

    /// - Parameters:
    ///   - micStartOffset / systemStartOffset: seconds between the moment Record was
    ///     pressed and that stream's first buffer of audio. Added to that stream's
    ///     segment times so both streams end up on one clock.
    static func process(folder: URL,
                        startedAt: Date,
                        duration: TimeInterval,
                        micStartOffset: TimeInterval,
                        systemStartOffset: TimeInterval,
                        problems: [String] = [],
                        progress: (@Sendable (String) -> Void)? = nil) async -> Outcome {

        var outcome = Outcome()
        outcome.problems = problems
        outcome.timings["recording"] = duration

        // The audio may still be the raw `.caf` (straight after a Meeting) or the shrunk
        // `.m4a` (any later re-run) — both read the same way.
        let micURL = MeetingFolder.micAudioURL(in: folder)
        let systemURL = MeetingFolder.systemAudioURL(in: folder)

        var sources: [(url: URL, name: String, speaker: String, label: String, offset: TimeInterval)] = []
        if let micURL {
            sources.append((micURL, micURL.lastPathComponent, NotetakerSettings.speakerName, "Mic stream", micStartOffset))
        }
        if let systemURL {
            sources.append((systemURL, systemURL.lastPathComponent, "Others", "System stream", systemStartOffset))
        }

        var segments: [TranscriptSegment] = []
        for source in sources {
            outcome.fileNames.append(source.name)

            progress?("Transcribing \(source.label)…")
            let began = Date()
            do {
                let found = try await Transcriber.transcribe(fileURL: source.url, speaker: source.speaker)
                segments.append(contentsOf: found.map { $0.shifted(by: source.offset) })
            } catch {
                outcome.problems.append(
                    "\(source.label) (\(source.name)) could not be transcribed: \(error.localizedDescription)")
            }
            outcome.timings["transcribe_\(source.speaker.lowercased())"] = Date().timeIntervalSince(began)
        }

        // Drop Mic-stream segments that are really the far side leaking into the microphone.
        let result = BleedFilter.analyze(segments: segments,
                                         micFileURL: micURL,
                                         systemFileURL: systemURL,
                                         micStartOffset: micStartOffset,
                                         systemStartOffset: systemStartOffset)

        outcome.segments = result.kept
        outcome.decisions = result.decisions
        outcome.droppedText = result.droppedText
        outcome.droppedEnergy = result.droppedEnergy

        // Always write the Transcript, even if transcription failed — the audio is kept either way.
        let markdown = TranscriptWriter.render(segments: outcome.segments,
                                               startedAt: startedAt,
                                               duration: duration,
                                               fileNames: outcome.fileNames,
                                               problems: outcome.problems)
        try? markdown.write(to: folder.appendingPathComponent(MeetingFolder.transcriptFileName),
                            atomically: true, encoding: .utf8)

        if let data = TranscriptWriter.segmentsJSON(outcome.decisions) {
            try? data.write(to: folder.appendingPathComponent(MeetingFolder.segmentsFileName),
                            options: .atomic)
        }

        return outcome
    }

    /// The `meeting.json` keys the processor owns, so the app and `--reprocess` write the same ones.
    static func metadataExtras(micStartOffset: TimeInterval,
                               systemStartOffset: TimeInterval,
                               outcome: Outcome) -> [String: Any] {
        [
            "micStartOffsetSeconds": (micStartOffset * 100).rounded() / 100,
            "systemStartOffsetSeconds": (systemStartOffset * 100).rounded() / 100,
            "bleed_dropped_text": outcome.droppedText,
            "bleed_dropped_energy": outcome.droppedEnergy
        ]
    }

    /// Re-run transcription, alignment, bleed filtering and the Transcript on a folder that
    /// already has audio in it. Used by `--reprocess`; never touches the Summary.
    static func reprocess(folder: URL, progress: (@Sendable (String) -> Void)? = nil) async -> Outcome {
        let metadataURL = folder.appendingPathComponent(MeetingFolder.metadataFileName)
        let payload = (try? Data(contentsOf: metadataURL))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]

        let startedAt = (payload["startedAt"] as? String)
            .flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()
        let micOffset = payload["micStartOffsetSeconds"] as? Double ?? 0
        let systemOffset = payload["systemStartOffsetSeconds"] as? Double ?? 0

        var duration = payload["durationSeconds"] as? Double ?? 0
        if duration <= 0 {
            let micLength = MeetingFolder.micAudioURL(in: folder)
                .map { AudioEnergy.duration(ofFileAt: $0) } ?? 0
            let systemLength = MeetingFolder.systemAudioURL(in: folder)
                .map { AudioEnergy.duration(ofFileAt: $0) } ?? 0
            duration = max(micLength + micOffset, systemLength + systemOffset)
        }

        let outcome = await process(folder: folder,
                                    startedAt: startedAt,
                                    duration: duration,
                                    micStartOffset: micOffset,
                                    systemStartOffset: systemOffset,
                                    progress: progress)

        var extras = metadataExtras(micStartOffset: micOffset,
                                    systemStartOffset: systemOffset,
                                    outcome: outcome)
        var timings = (payload["timingsSeconds"] as? [String: Any]) ?? [:]
        timings.removeValue(forKey: "bleed_segments_dropped")   // replaced by the two counts above
        for (key, value) in outcome.timings { timings[key] = (value * 100).rounded() / 100 }
        extras["timingsSeconds"] = timings
        extras["files"] = outcome.fileNames        // keep meeting.json on the names actually on disk
        if payload["durationSeconds"] == nil {
            // A Meeting recovered after a crash never had its length written down.
            extras["durationSeconds"] = (duration * 100).rounded() / 100
        }
        MeetingMetadata.patch(at: metadataURL, with: extras)

        return outcome
    }
}
