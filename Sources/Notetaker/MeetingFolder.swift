import Foundation

/// The one folder per Meeting under the meetings folder (see `NotetakerSettings`).
struct MeetingFolder {
    let url: URL
    let startedAt: Date

    /// What the recorders write while a Meeting is running: lossless raw audio.
    static let micFileName = "mic.caf"
    static let systemFileName = "system.caf"
    /// What is left on disk afterwards, once the audio has been shrunk.
    static let micCompressedFileName = "mic.m4a"
    static let systemCompressedFileName = "system.m4a"
    static let transcriptFileName = "transcript.md"
    static let metadataFileName = "meeting.json"
    static let segmentsFileName = "segments.json"
    /// The optional Video, written only when Chris asked for one.
    static let videoFileName = "video.mp4"
    /// The written account of what was on screen during the Meeting.
    static let screenLogFileName = "screen-log.md"
    /// The kept Frames, named by how far into the Meeting they were taken.
    static let framesDirectoryName = "frames"

    /// The two streams, each as (what it's recorded as, what it becomes after shrinking).
    static let audioPairs: [(raw: String, compressed: String)] = [
        (micFileName, micCompressedFileName),
        (systemFileName, systemCompressedFileName)
    ]

    /// Every audio file name a finished Meeting folder might hold.
    static let allAudioFileNames = [micFileName, micCompressedFileName,
                                    systemFileName, systemCompressedFileName]

    var micFileURL: URL { url.appendingPathComponent(Self.micFileName) }
    var systemFileURL: URL { url.appendingPathComponent(Self.systemFileName) }

    /// Whichever of `mic.caf` / `mic.m4a` is actually there — a Meeting folder holds the
    /// raw file until the audio has been shrunk, and the small one from then on.
    static func micAudioURL(in folder: URL) -> URL? {
        firstExisting(in: folder, named: [micFileName, micCompressedFileName])
    }

    static func systemAudioURL(in folder: URL) -> URL? {
        firstExisting(in: folder, named: [systemFileName, systemCompressedFileName])
    }

    private static func firstExisting(in folder: URL, named names: [String]) -> URL? {
        for name in names {
            let candidate = folder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }
    var transcriptURL: URL { url.appendingPathComponent(Self.transcriptFileName) }
    var metadataURL: URL { url.appendingPathComponent(Self.metadataFileName) }
    var segmentsURL: URL { url.appendingPathComponent(Self.segmentsFileName) }
    var videoURL: URL { url.appendingPathComponent(Self.videoFileName) }
    var screenLogURL: URL { url.appendingPathComponent(Self.screenLogFileName) }
    var framesURL: URL { url.appendingPathComponent(Self.framesDirectoryName, isDirectory: true) }

    /// `withWhom` is whatever Chris typed in the "Who is this with?" box at Start. When it
    /// has something in it the folder becomes "2026-09-10 1100 Acme Jordan Lee";
    /// blank keeps the plain timestamp name.
    static func create(at date: Date = Date(), withWhom: String? = nil) throws -> MeetingFolder {
        let root = NotetakerSettings.meetingsRoot

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmm"

        var baseName = formatter.string(from: date)
        if let tidy = safeNamePart(withWhom), !tidy.isEmpty {
            baseName += " " + tidy
        }

        var folderURL = root.appendingPathComponent(baseName, isDirectory: true)

        // Two Meetings in the same minute shouldn't collide.
        var suffix = 2
        while FileManager.default.fileExists(atPath: folderURL.path) {
            folderURL = root.appendingPathComponent("\(baseName)-\(suffix)", isDirectory: true)
            suffix += 1
        }

        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        return MeetingFolder(url: folderURL, startedAt: date)
    }

    /// Turn what Chris typed into something a folder name can hold: no slashes, no colons,
    /// no line breaks, no runs of spaces, and short enough to stay readable in Finder.
    static func safeNamePart(_ text: String?) -> String? {
        guard let text else { return nil }
        let unsafe = CharacterSet(charactersIn: "/\\:?%*|\"<>")
            .union(.controlCharacters)
            .union(.illegalCharacters)
        let cleaned = String(text.unicodeScalars.map { unsafe.contains($0) ? " " : Character($0) })
        let words = cleaned.split(whereSeparator: { $0 == " " || $0 == "\t" })
        var tidy = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        // A leading dot would hide the folder; a long one just gets unwieldy.
        while tidy.hasPrefix(".") { tidy.removeFirst() }
        if tidy.count > 60 {
            tidy = String(tidy.prefix(60)).trimmingCharacters(in: .whitespaces)
        }
        return tidy.isEmpty ? nil : tidy
    }
}

/// Builds `transcript.md` and `meeting.json`.
enum TranscriptWriter {

    /// A gap longer than this between one speaker's lines starts a new paragraph.
    static let paragraphPause: TimeInterval = 3
    /// No paragraph runs longer than this before a new timestamp is given.
    static let paragraphMaxLength: TimeInterval = 45

    /// Merge both streams into one timeline and render the Markdown Transcript.
    static func render(segments: [TranscriptSegment],
                       startedAt: Date,
                       duration: TimeInterval,
                       fileNames: [String],
                       problems: [String]) -> String {

        let header = DateFormatter()
        header.locale = Locale(identifier: "en_US_POSIX")
        header.dateFormat = "yyyy-MM-dd HH:mm"

        var lines: [String] = []
        lines.append("# Meeting — \(header.string(from: startedAt))")
        lines.append("Duration: \(clock(duration)) · Files: \(fileNames.joined(separator: ", "))")
        lines.append("")

        if !problems.isEmpty {
            lines.append("> **The audio was saved, but transcription had a problem:**")
            for problem in problems {
                lines.append("> - \(problem)")
            }
            lines.append("")
        }

        // One timeline, sorted by start time, consecutive same-speaker segments joined,
        // but a pause of more than `paragraphPause` or a paragraph running past
        // `paragraphMaxLength` starts a new one, so a long monologue (a road-capture voice
        // memo is one speaker throughout) still gets timestamps to jump to.
        let ordered = segments.sorted { $0.start < $1.start }
        var paragraphs: [(speaker: String, start: TimeInterval, end: TimeInterval, text: String)] = []

        for segment in ordered {
            if var last = paragraphs.last, last.speaker == segment.speaker,
               segment.start - last.end <= paragraphPause,
               segment.start - last.start < paragraphMaxLength {
                last.text += " " + segment.text
                last.end = max(last.end, segment.end)
                paragraphs[paragraphs.count - 1] = last
            } else {
                paragraphs.append((segment.speaker, segment.start, segment.end, segment.text))
            }
        }

        if paragraphs.isEmpty && problems.isEmpty {
            lines.append("_No speech was detected in either stream._")
        }

        for paragraph in paragraphs {
            let text = paragraph.text
                .replacingOccurrences(of: "  ", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            lines.append("[\(timestamp(paragraph.start))] \(paragraph.speaker): \(text)")
            lines.append("")
        }

        return lines.joined(separator: "\n")
    }

    static func metadata(startedAt: Date,
                         duration: TimeInterval,
                         fileNames: [String],
                         engine: String,
                         timings: [String: Double],
                         problems: [String],
                         extras: [String: Any] = [:]) -> Data? {
        var payload: [String: Any] = [
            "startedAt": ISO8601DateFormatter().string(from: startedAt),
            "durationSeconds": round(duration * 100) / 100,
            "files": fileNames,
            "transcriptionEngine": engine,
            "timingsSeconds": timings.mapValues { round($0 * 100) / 100 },
            "problems": problems
        ]
        for (key, value) in extras { payload[key] = value }
        return try? JSONSerialization.data(withJSONObject: payload,
                                           options: [.prettyPrinted, .sortedKeys])
    }

    /// Every raw segment and what the BleedFilter decided about it — the diagnostic that
    /// makes a bad filtering pass explainable after the fact.
    static func segmentsJSON(_ decisions: [SegmentDecision]) -> Data? {
        func rounded(_ value: Double, _ places: Double = 100) -> Double {
            (value * places).rounded() / places
        }
        let rows: [[String: Any]] = decisions.map { decision in
            var row: [String: Any] = [
                "speaker": decision.speaker,
                "start": rounded(decision.start),
                "end": rounded(decision.end),
                "text": decision.text,
                "wordOverlap": rounded(decision.wordOverlap),
                "dropped": decision.dropped,
                "reason": decision.reason
            ]
            row["micDb"] = decision.micDb.map { rounded($0, 10) } ?? NSNull()
            row["systemDb"] = decision.systemDb.map { rounded($0, 10) } ?? NSNull()
            return row
        }
        return try? JSONSerialization.data(withJSONObject: ["segments": rows],
                                           options: [.prettyPrinted, .sortedKeys])
    }

    /// `HH:MM:SS` for the inline timestamps.
    static func timestamp(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded(.down))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    /// `MM:SS` (or `H:MM:SS`) for the duration line and the on-screen timer.
    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, (total % 3600) / 60, total % 60)
        }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
