import Foundation

// MARK: - What one Frame turns into

/// One line of the Screen log: what one kept Frame showed.
struct ScreenEntry: Codable {
    var timestamp: String          // hh:mm:ss, measured from the start of the Meeting
    let software: String
    let screen: String
    let what_is_shown: String
    let named_tools: [String]
    let field_names: [String]
    let counts: [String]
    let workflow_step: String
    let confidence: String
    /// The picture this came from, e.g. `frames/001405.jpg`. Filled in by Notetaker, not by Claude.
    var frame: String?
}

/// A note the Screen capture itself left, such as the watched window being closed.
struct ScreenNote: Codable {
    let text: String
    /// Seconds into the Meeting, when that could be worked out from the note's clock time.
    let elapsedSeconds: Double?
}

/// Everything the Screen log knows, kept next to `screen-log.md` so a re-run only has to
/// describe the Frames it has not already done.
struct ScreenLogFile: Codable {
    var entries: [ScreenEntry] = []
    var notes: [ScreenNote] = []
}

enum ScreenLogOutcome {
    /// Screen capture was off, or nothing was worth keeping. Nothing to do.
    case noFrames
    /// Every Frame already has a line.
    case alreadyDone(described: Int)
    case described(count: Int, total: Int, seconds: Double)
    /// Some batches worked, one did not. The Summary still runs.
    case failure(described: Int, remaining: Int, reason: String)
}

// MARK: - Turning Frames into the Screen log

/// Writes `screen-log.md`: the timestamped account of what was on screen, built by showing
/// the kept Frames to Claude ten at a time.
///
/// It runs after the Transcript is written and before the Summary, so the Summary can be
/// handed the finished Screen log and carry a "Tools observed" section. Everything about it
/// is optional: if Claude is unreachable, or the usage limit has been hit, the Meeting is
/// marked so it can be picked up again later and the Summary runs regardless. The Transcript
/// and the audio are never touched.
///
/// Settings come from the measurements in
/// `.scratch/notetaker-v2/research/frame-sampling-and-claude-description.md`: ten Frames per
/// call (about thirty-five seconds each), one call at a time, the Read tool pointed at the
/// Meeting's own `frames` folder, and about thirty seconds of the transcript either side of
/// each Frame so software named out loud can be recognised.
enum ScreenLogger {

    static let pendingFileName = "screen-log-pending.json"
    static let dataFileName = "screen-log.json"
    static let batchSize = 10
    static let transcriptWindow: TimeInterval = 30
    static let engineName = "Claude Code CLI (claude -p, model sonnet, Read tool)"

    // MARK: - Prompt and schema

    static let systemPrompt = """
    You are writing the "what was on screen" log for a recorded discovery call. You are given \
    screenshots taken from the recording, one per file, named HHMMSS.jpg for the time in the \
    meeting.

    For each file, in the order given, return one entry:
    - timestamp: the file's HHMMSS as hh:mm:ss.
    - software: the product or app on screen, named exactly as it appears (a window title, logo, \
    or page header). If you cannot name it, write "unidentified" and describe the kind of tool in \
    what_is_shown. Never guess a brand.
    - screen: the page, tab, or view, copied from the on-screen label.
    - what_is_shown: one or two plain sentences a salesman could read back. No advice, no \
    sentiment.
    - named_tools: every other product, vendor, integration, or file format named anywhere on \
    screen, copied exactly. Empty array if none.
    - field_names: form fields, column headers, and menu labels visible, copied exactly. At most 12.
    - counts: any numbers, dollar amounts, dates, or record counts visible, copied exactly as \
    shown. Empty array if none.
    - workflow_step: the step of their process this screen represents, in their own words if \
    labelled, otherwise a short plain phrase.
    - confidence: high if you can read the labels, medium if partly legible, low if you are \
    inferring.

    Copy text exactly. Never invent a product name, a number, or a field that is not visible.

    Never use an em dash or an en dash anywhere in your answer. Where you would join two     labels with a dash, use a colon or a comma instead: write "CRM: Command Center", not     "CRM — Command Center".

    You may also be given what was said around each frame. A name heard in speech may be used \
    only when it is consistent with what is on the screen, and any entry named from speech rather \
    than from the screen must have confidence medium.
    """

    static let jsonSchema = """
    {"$schema":"http://json-schema.org/draft-07/schema#","type":"object",\
    "additionalProperties":false,"required":["entries"],"properties":{\
    "entries":{"type":"array","items":{"type":"object","additionalProperties":false,\
    "required":["timestamp","software","screen","what_is_shown","named_tools","field_names",\
    "counts","workflow_step","confidence"],"properties":{\
    "timestamp":{"type":"string"},\
    "software":{"type":"string"},\
    "screen":{"type":"string"},\
    "what_is_shown":{"type":"string"},\
    "named_tools":{"type":"array","items":{"type":"string"}},\
    "field_names":{"type":"array","items":{"type":"string"}},\
    "counts":{"type":"array","items":{"type":"string"}},\
    "workflow_step":{"type":"string"},\
    "confidence":{"type":"string","enum":["high","medium","low"]}}}}}}
    """

    private struct BatchAnswer: Codable {
        let entries: [ScreenEntry]
    }

    // MARK: - The Frames on disk

    struct FrameFile {
        let name: String            // "001405.jpg"
        let elapsed: TimeInterval
        let url: URL
        var relativePath: String { "\(MeetingFolder.framesDirectoryName)/\(name)" }
    }

    /// Every kept Frame in a Meeting folder, earliest first.
    static func frames(in folder: URL) -> [FrameFile] {
        let directory = folder.appendingPathComponent(MeetingFolder.framesDirectoryName,
                                                      isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return files
            .filter { $0.pathExtension.lowercased() == "jpg" }
            .compactMap { url -> FrameFile? in
                guard let elapsed = FrameSampler.elapsed(fromStamp: url.deletingPathExtension()
                                                                       .lastPathComponent)
                else { return nil }
                return FrameFile(name: url.lastPathComponent, elapsed: elapsed, url: url)
            }
            .sorted { $0.elapsed < $1.elapsed }
    }

    // MARK: - The whole job

    /// Describe every Frame that does not have a line yet, then write `screen-log.md`.
    /// Safe to call on any Meeting folder: with no Frames it does nothing at all.
    @discardableResult
    static func describeIfNeeded(folder: URL,
                                 progress: (@Sendable (String) -> Void)? = nil) async -> ScreenLogOutcome {

        let allFrames = frames(in: folder)
        var stored = readData(folder: folder)
        stored.notes = mergedNotes(existing: stored.notes, folder: folder)

        guard !allFrames.isEmpty else {
            // Nothing was captured, but a capture note may still be waiting to be kept.
            if !stored.notes.isEmpty {
                writeData(stored, folder: folder)
                writeMarkdown(stored, folder: folder)
            }
            return .noFrames
        }

        let done = Set(stored.entries.compactMap { $0.frame })
        let todo = allFrames.filter { !done.contains($0.relativePath) }

        guard !todo.isEmpty else {
            writeData(stored, folder: folder)
            writeMarkdown(stored, folder: folder)
            clearPending(folder: folder)
            return .alreadyDone(described: stored.entries.count)
        }

        let transcript = TranscriptContext(folder: folder)
        let began = Date()
        var describedNow = 0
        var failure: String?

        let batches = stride(from: 0, to: todo.count, by: batchSize).map {
            Array(todo[$0..<min($0 + batchSize, todo.count)])
        }

        progress?(describingMessage(remaining: todo.count, done: 0, total: allFrames.count))

        for batch in batches {
            let outcome = await describeBatch(batch, folder: folder, transcript: transcript)
            switch outcome {
            case .failure(let reason):
                failure = reason
            case .success(let entries):
                stored.entries.append(contentsOf: entries)
                describedNow += entries.count
                // Write as we go, so a limit half way through never loses the finished half.
                writeData(stored, folder: folder)
                writeMarkdown(stored, folder: folder)
                progress?(describingMessage(remaining: todo.count - describedNow,
                                            done: describedNow,
                                            total: allFrames.count))
            }
            if failure != nil { break }
        }

        writeData(stored, folder: folder)
        writeMarkdown(stored, folder: folder)

        let seconds = Date().timeIntervalSince(began)
        let remaining = allFrames.count - stored.entries.count

        if let failure {
            writePending(folder: folder, error: failure, remaining: remaining)
            return .failure(described: stored.entries.count, remaining: remaining, reason: failure)
        }

        clearPending(folder: folder)
        MeetingMetadata.patch(at: folder.appendingPathComponent(MeetingFolder.metadataFileName), with: [
            "screen_log_engine": engineName,
            "screen_log_frames": allFrames.count,
            "screen_log_seconds": round(seconds * 100) / 100,
            "screen_log_status": "done"
        ])
        return .described(count: describedNow, total: allFrames.count, seconds: seconds)
    }

    private static func describingMessage(remaining: Int, done: Int, total: Int) -> String {
        if done == 0 {
            return "Describing \(remaining) screen\(remaining == 1 ? "" : "s")…"
        }
        return "Describing screens (\(done) of \(total))…"
    }

    // MARK: - One batch

    private enum BatchOutcome {
        case success([ScreenEntry])
        case failure(String)
    }

    private static func describeBatch(_ batch: [FrameFile],
                                      folder: URL,
                                      transcript: TranscriptContext) async -> BatchOutcome {

        let framesDirectory = folder.appendingPathComponent(MeetingFolder.framesDirectoryName,
                                                            isDirectory: true)
        let arguments = [
            "-p",
            "--safe-mode",
            "--model", "sonnet",
            "--tools", "Read",
            "--add-dir", framesDirectory.path,
            "--disable-slash-commands",
            "--no-session-persistence",
            "--system-prompt", systemPrompt,
            "--output-format", "json",
            "--json-schema", jsonSchema,
            "--max-turns", "16",
            prompt(for: batch, transcript: transcript)
        ]

        // stdin is closed on purpose: the CLI waits three seconds for input otherwise.
        let outcome = await Summarizer.callClaude(arguments: arguments,
                                                  stdinText: nil,
                                                  timeout: 600)

        switch outcome {
        case .failure(let reason):
            return .failure(reason)
        case .success(let data, _):
            guard let answer = try? JSONDecoder().decode(BatchAnswer.self, from: data) else {
                return .failure("Claude described the screens in an unexpected shape.")
            }
            return .success(match(answer.entries, to: batch))
        }
    }

    /// Put each returned entry against the Frame it belongs to, by its time first and by
    /// its position only when the count lines up exactly.
    private static func match(_ entries: [ScreenEntry], to batch: [FrameFile]) -> [ScreenEntry] {
        var byStamp: [String: ScreenEntry] = [:]
        for entry in entries {
            let digits = entry.timestamp.filter { $0.isNumber }
            if digits.count == 6 { byStamp[digits] = entry }
        }

        var result: [ScreenEntry] = []
        for (index, frame) in batch.enumerated() {
            let stamp = FrameSampler.stamp(forElapsed: frame.elapsed)
            var entry = byStamp[stamp]
            if entry == nil, entries.count == batch.count { entry = entries[index] }
            guard var found = entry else { continue }
            found.timestamp = TranscriptWriter.timestamp(frame.elapsed)
            found.frame = frame.relativePath
            result.append(found)
        }
        return result
    }

    private static func prompt(for batch: [FrameFile], transcript: TranscriptContext) -> String {
        var lines: [String] = []
        lines.append("Read these frames in order and log them, one entry each:")
        for frame in batch {
            lines.append(frame.url.path)
        }

        let context = batch.compactMap { frame -> String? in
            let said = transcript.lines(around: frame.elapsed, window: transcriptWindow)
            guard !said.isEmpty else { return nil }
            return "\(frame.name)\n" + said.joined(separator: "\n")
        }
        if !context.isEmpty {
            lines.append("")
            lines.append("What was said around each frame, for context only:")
            lines.append("")
            lines.append(context.joined(separator: "\n\n"))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - screen-log.json

    static func readData(folder: URL) -> ScreenLogFile {
        let url = folder.appendingPathComponent(dataFileName)
        guard let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(ScreenLogFile.self, from: data) else {
            return ScreenLogFile()
        }
        return stored
    }

    private static func writeData(_ stored: ScreenLogFile, folder: URL) {
        guard let data = try? JSONEncoder.pretty.encode(stored) else { return }
        try? data.write(to: folder.appendingPathComponent(dataFileName), options: .atomic)
    }

    // MARK: - Keeping the capture notes

    /// The Screen capture writes its own plain lines into `screen-log.md` while a Meeting
    /// runs ("Screen capture stopped at 11:41:12"). Those are read back and kept, in time
    /// order, when the file is rewritten.
    private static func mergedNotes(existing: [ScreenNote], folder: URL) -> [ScreenNote] {
        let url = folder.appendingPathComponent(MeetingFolder.screenLogFileName)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return existing }

        let startedAt = meetingStart(folder: folder)
        var notes = existing
        var seen = Set(existing.map { $0.text })

        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            let tidy = line.trimmingCharacters(in: .whitespaces)
            guard !tidy.isEmpty else { continue }
            // Skip the heading, the standfirst, and anything this file wrote itself.
            guard !tidy.hasPrefix("#"), !tidy.hasPrefix("-"), !line.hasPrefix(" "),
                  !tidy.hasPrefix("What was on screen"), !tidy.hasPrefix("_") else { continue }
            guard !seen.contains(tidy) else { continue }
            seen.insert(tidy)
            notes.append(ScreenNote(text: tidy, elapsedSeconds: elapsed(inLine: tidy,
                                                                        startedAt: startedAt)))
        }
        return notes
    }

    /// Turn the `11:41:12` in a capture note into seconds into the Meeting.
    private static func elapsed(inLine line: String, startedAt: Date?) -> Double? {
        guard let startedAt else { return nil }
        guard let range = line.range(of: "[0-9]{2}:[0-9]{2}:[0-9]{2}", options: .regularExpression)
        else { return nil }

        let parts = line[range].split(separator: ":").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        var pieces = calendar.dateComponents([.year, .month, .day], from: startedAt)
        pieces.hour = parts[0]
        pieces.minute = parts[1]
        pieces.second = parts[2]
        guard var moment = calendar.date(from: pieces) else { return nil }
        // A Meeting that ran past midnight puts the note on the next day.
        if moment < startedAt { moment = moment.addingTimeInterval(24 * 3600) }
        return max(0, moment.timeIntervalSince(startedAt))
    }

    private static func meetingStart(folder: URL) -> Date? {
        let url = folder.appendingPathComponent(MeetingFolder.metadataFileName)
        guard let data = try? Data(contentsOf: url),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = payload["startedAt"] as? String else { return nil }
        return ISO8601DateFormatter().date(from: text)
    }

    // MARK: - screen-log.md

    /// Rebuild the whole file: heading, one bullet per Frame in time order with the capture
    /// notes slotted in, then the "Tools observed" rollup.
    static func writeMarkdown(_ stored: ScreenLogFile, folder: URL) {
        let facts = MeetingMetadata.read(folder: folder)

        var heading = "# Screen log"
        if let when = facts.startedAtText { heading += ", \(when)" }
        if let duration = facts.duration { heading += " (\(TranscriptWriter.clock(duration)))" }

        var lines: [String] = [heading, ""]
        lines.append("What was on screen during the call, in order. Times match transcript.md.")
        lines.append("")

        // One list, Frames and capture notes together, earliest first.
        enum Item {
            case entry(ScreenEntry)
            case note(ScreenNote)
        }
        var items: [(at: Double, order: Int, item: Item)] = []
        for (index, entry) in stored.entries.enumerated() {
            items.append((seconds(from: entry.timestamp) ?? 0, index, .entry(entry)))
        }
        for (index, note) in stored.notes.enumerated() {
            // A note with no readable time goes last, where it cannot mislead.
            items.append((note.elapsedSeconds ?? Double.greatestFiniteMagnitude,
                          10_000 + index, .note(note)))
        }
        items.sort { ($0.at, $0.order) < ($1.at, $1.order) }

        if items.isEmpty {
            lines.append("_Nothing was captured from the screen._")
            lines.append("")
        }

        for item in items {
            switch item.item {
            case .note(let note):
                let when = note.elapsedSeconds.map { "[\(TranscriptWriter.timestamp($0))] " } ?? ""
                lines.append("- **\(when)Screen capture.** \(plain(note.text))")
                lines.append("")
            case .entry(let entry):
                lines.append(contentsOf: bullet(for: entry))
            }
        }

        let tools = toolsObserved(stored.entries)
        if !tools.isEmpty {
            lines.append("## Tools observed")
            lines.append("")
            for tool in tools {
                lines.append("- \(tool)")
            }
            lines.append("")
        }

        let text = lines.joined(separator: "\n")
        try? text.write(to: folder.appendingPathComponent(MeetingFolder.screenLogFileName),
                        atomically: true, encoding: .utf8)
    }

    private static func bullet(for entry: ScreenEntry) -> [String] {
        var lines: [String] = []
        let uncertain = entry.confidence.lowercased() == "low"
        let name = plain(uncertain ? "unidentified" : entry.software)
        let screen = plain(entry.screen)
        var title = "- **[\(entry.timestamp)] \(name)"
        if !screen.isEmpty { title += ": \(screen)" }
        title += ".**"
        let shown = plain(entry.what_is_shown)
        if !shown.isEmpty { title += " \(shown)" }
        if uncertain { title += " (not certain)" }
        lines.append(title)

        if !entry.field_names.isEmpty {
            lines.append("  Fields: " + entry.field_names.map(plain).joined(separator: " · "))
        }
        if !entry.counts.isEmpty {
            lines.append("  On screen: " + entry.counts.map(plain).joined(separator: " · "))
        }
        if !entry.named_tools.isEmpty {
            lines.append("  Also named: " + entry.named_tools.map(plain).joined(separator: " · "))
        }

        var tail = "  "
        if !entry.workflow_step.isEmpty { tail += "Step: \(plain(entry.workflow_step)) · " }
        tail += entry.frame ?? ""
        lines.append(tail)
        lines.append("")
        return lines
    }

    /// The rollup at the end of the file: one line per piece of software, with where it was
    /// seen and when.
    static func toolsObserved(_ entries: [ScreenEntry]) -> [String] {
        var order: [String] = []
        var screens: [String: [String]] = [:]
        var times: [String: [String]] = [:]

        for entry in entries {
            let name = plain(entry.software).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name.lowercased() != "unidentified",
                  entry.confidence.lowercased() != "low" else { continue }
            if screens[name] == nil {
                order.append(name)
                screens[name] = []
                times[name] = []
            }
            let screen = plain(entry.screen).trimmingCharacters(in: .whitespaces)
            if !screen.isEmpty, !(screens[name]?.contains(screen) ?? false) {
                screens[name]?.append(screen)
            }
            times[name]?.append(entry.timestamp)
        }

        return order.map { name in
            var line = name
            let views = (screens[name] ?? []).prefix(3).joined(separator: ", ")
            if !views.isEmpty { line += ", \(views)" }
            let when = (times[name] ?? []).prefix(6).joined(separator: ", ")
            if !when.isEmpty { line += ": seen \(when)" }
            return line
        }
    }

    /// Chris does not want em dashes in anything Notetaker writes, and Claude reaches for
    /// them constantly ("CRM — Command Center"). Any dash of that kind in returned text
    /// becomes a comma and a space before it reaches `screen-log.md`.
    static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "\\s*[\u{2014}\u{2013}]\\s*",
                                  with: ", ",
                                  options: .regularExpression)
            .replacingOccurrences(of: " ,", with: ",")
            .replacingOccurrences(of: ",,", with: ",")
            .trimmingCharacters(in: .whitespaces)
    }

    /// The Screen log as the Summary should see it, or nil when there is not one worth sending.
    static func textForSummary(folder: URL) -> String? {
        let url = folder.appendingPathComponent(MeetingFolder.screenLogFileName)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        guard text.contains("- **[") else { return nil }
        return text
    }

    private static func seconds(from timestamp: String) -> Double? {
        let parts = timestamp.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Double(parts[0] * 3600 + parts[1] * 60 + parts[2])
    }

    // MARK: - Picking it up again later

    private static func writePending(folder: URL, error: String, remaining: Int) {
        let payload: [String: Any] = [
            "error": error,
            "frames_left": remaining,
            "attempted_at": ISO8601DateFormatter().string(from: Date())
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload,
                                                  options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: folder.appendingPathComponent(pendingFileName), options: .atomic)
        }
        MeetingMetadata.patch(at: folder.appendingPathComponent(MeetingFolder.metadataFileName), with: [
            "screen_log_engine": engineName,
            "screen_log_status": "pending",
            "screen_log_frames_left": remaining
        ])
    }

    private static func clearPending(folder: URL) {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(pendingFileName))
    }

    /// Every Meeting folder whose Screen log never finished, oldest first.
    static func pendingFolders() -> [URL] {
        let root = NotetakerSettings.meetingsRoot
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }

        return children
            .filter { $0.hasDirectoryPath }
            .filter { FileManager.default.fileExists(
                atPath: $0.appendingPathComponent(pendingFileName).path) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Turns a raw error into something Chris can act on.
    static func plainReason(_ error: String) -> String {
        let lowered = error.lowercased()
        if lowered.contains("login expired") || lowered.contains("please run /login") {
            return "screen log paused — your Claude sign-in expired. Open Terminal, run claude, sign in."
        }
        if lowered.contains("limit") || lowered.contains("resets") {
            let trimmed = error.split(separator: "\n").first.map(String.init) ?? error
            return "screen log paused — Claude usage limit: \(trimmed)"
        }
        if lowered.contains("not found") {
            return "screen log paused — Claude Code wasn't found on this Mac."
        }
        return "screen log paused"
    }
}

// MARK: - The transcript around a Frame

/// Reads `transcript.md` once and hands back the few lines spoken around a given moment.
struct TranscriptContext {
    private struct Paragraph {
        let start: Double
        let end: Double
        let text: String
    }

    private let paragraphs: [Paragraph]

    init(folder: URL) {
        let url = folder.appendingPathComponent(MeetingFolder.transcriptFileName)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            paragraphs = []
            return
        }

        var found: [(start: Double, text: String)] = []
        for raw in text.split(separator: "\n") {
            let line = String(raw)
            guard line.hasPrefix("["), line.count > 11 else { continue }
            let stamp = String(line.dropFirst().prefix(8))
            let parts = stamp.split(separator: ":").compactMap { Int($0) }
            guard parts.count == 3 else { continue }
            found.append((Double(parts[0] * 3600 + parts[1] * 60 + parts[2]), line))
        }

        // A paragraph runs until the next one starts; the last one gets a generous tail.
        paragraphs = found.enumerated().map { index, item in
            let next = index + 1 < found.count ? found[index + 1].start : item.start + 120
            return Paragraph(start: item.start, end: next, text: item.text)
        }
    }

    /// The spoken lines overlapping the seconds either side of `moment`, trimmed so one long
    /// paragraph cannot swamp the batch.
    func lines(around moment: Double, window: TimeInterval) -> [String] {
        let from = moment - window
        let to = moment + window
        return paragraphs
            .filter { $0.end > from && $0.start < to }
            .map { paragraph -> String in
                paragraph.text.count > 600
                    ? String(paragraph.text.prefix(600)) + "…"
                    : paragraph.text
            }
    }
}
