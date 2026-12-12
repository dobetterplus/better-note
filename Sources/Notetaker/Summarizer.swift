import Foundation

// MARK: - The shape Claude must return

struct MeetingSummary: Codable {
    struct Bullet: Codable {
        let text: String
        let timestamp: String
    }

    struct ActionItem: Codable {
        let owner: String
        let what: String
        let when: String
        let timestamp: String
    }

    /// One piece of software the client showed, drawn from the Screen log. Only present
    /// when this Meeting had a Screen log to read.
    struct ToolObserved: Codable {
        let name: String
        let used_for: String
        let what_was_seen: String
        let timestamp: String
    }

    let title: String
    let summary: [Bullet]
    let action_items: [ActionItem]
    let open_items: [Bullet]
    let tools_observed: [ToolObserved]?
}

/// What one `claude -p` call came back with: the structured answer as JSON, or a reason.
enum ClaudeOutcome {
    case success(Data, seconds: Double)
    case failure(String)
}

/// The same call, when the answer is plain text rather than a filled-in schema.
enum ClaudeTextOutcome {
    case success(String, seconds: Double)
    case failure(String)
}

enum SummaryOutcome {
    case success(MeetingSummary, seconds: Double)
    case skippedEmpty
    case failure(String)
}

/// Turns a finished Transcript into `summary.md` + `summary.json` by shelling out to the
/// Claude Code CLI in print mode, which uses Chris's own Claude subscription login
/// (Keychain OAuth) — no API key, nothing metered.
enum Summarizer {

    static let engineName = "Claude Code CLI (claude -p, model sonnet)"
    static let pendingFileName = "summary-pending.json"
    static let summaryFileName = "summary.md"
    static let summaryJSONFileName = "summary.json"

    // MARK: - Prompt + schema

    static var systemPrompt: String { """
    You are writing the post-meeting note for \(NotetakerSettings.speakerName) from a verbatim transcript with \
    timestamps. Speakers are labeled "\(NotetakerSettings.speakerName)" and "Others".

    Produce exactly these four things:
    1. title: a short factual title, 8 words or fewer, drawn from what was actually discussed.
    2. summary: 4 to 8 bullets. Concrete, plain sentences. Copy every name, number, dollar \
    amount, and date exactly as spoken; never paraphrase a date or an amount. Each bullet carries \
    the timestamp (hh:mm:ss) of the passage it came from.
    3. action_items: one per commitment. owner is "\(NotetakerSettings.speakerName)", the person's name, or "Others". \
    what is the thing promised. when is the timing exactly as stated (quote it). If no owner or \
    no date was stated, write "no owner stated" / "no date stated"; never infer one. Include the \
    timestamp.
    4. open_items: questions left unresolved or things promised to be sent later, each with a \
    timestamp.

    Use timestamps copied from the transcript's [hh:mm:ss] markers. Do not add advice, coaching, \
    sentiment, or keywords. Never use em dashes or en dashes; use commas, colons, or periods. If the transcript is short, empty, or unintelligible, still return the \
    structure with whatever is genuinely there and leave the other arrays empty.
    """ }

    /// Added to the system prompt only when this Meeting has a Screen log to read.
    static let screensPromptAddition = """


    You are also given a screen log after the transcript: a timestamped account of what was \
    on the client's screen during the same meeting. Use it for one extra thing:
    5. tools_observed: one entry per piece of software the client actually showed. name is \
    the product exactly as the screen log names it (never a guess, and never "unidentified"). \
    used_for is what they use it for, in a few plain words. what_was_seen is the screen or \
    view that was on display. timestamp is when it was first seen. Leave the array empty if \
    the screen log names no software. Never add a tool that only came up in conversation.

    The screen log may also help the summary bullets: a screen the client walked through is a \
    fact about the meeting. Still copy names and numbers exactly.
    """

    /// Added to the system prompt only when this Meeting has a `copilot.md` with questions
    /// Chris did not get to. Without one, nothing about the Summary changes.
    static var copilotPromptAddition: String { """


    You are also given a short list of questions \(NotetakerSettings.speakerName) meant to ask on this call and did not \
    get to. Add each of them to open_items, in plain words, with the timestamp "00:00:00" \
    since they were never spoken. Keep the ones the transcript already covers out of the list.
    """ }

    static let jsonSchema = """
    {"$schema":"http://json-schema.org/draft-07/schema#","type":"object",\
    "additionalProperties":false,\
    "required":["title","summary","action_items","open_items"],"properties":{\
    "title":{"type":"string"},\
    "summary":{"type":"array","items":{"type":"object","additionalProperties":false,\
    "required":["text","timestamp"],"properties":{"text":{"type":"string"},\
    "timestamp":{"type":"string"}}}},\
    "action_items":{"type":"array","items":{"type":"object","additionalProperties":false,\
    "required":["owner","what","when","timestamp"],"properties":{"owner":{"type":"string"},\
    "what":{"type":"string"},"when":{"type":"string"},"timestamp":{"type":"string"}}}},\
    "open_items":{"type":"array","items":{"type":"object","additionalProperties":false,\
    "required":["text","timestamp"],"properties":{"text":{"type":"string"},\
    "timestamp":{"type":"string"}}}}}}
    """

    /// The same schema with `tools_observed` added, used only when a Screen log exists.
    static let jsonSchemaWithScreens = """
    {"$schema":"http://json-schema.org/draft-07/schema#","type":"object",\
    "additionalProperties":false,\
    "required":["title","summary","action_items","open_items","tools_observed"],"properties":{\
    "title":{"type":"string"},\
    "summary":{"type":"array","items":{"type":"object","additionalProperties":false,\
    "required":["text","timestamp"],"properties":{"text":{"type":"string"},\
    "timestamp":{"type":"string"}}}},\
    "action_items":{"type":"array","items":{"type":"object","additionalProperties":false,\
    "required":["owner","what","when","timestamp"],"properties":{"owner":{"type":"string"},\
    "what":{"type":"string"},"when":{"type":"string"},"timestamp":{"type":"string"}}}},\
    "open_items":{"type":"array","items":{"type":"object","additionalProperties":false,\
    "required":["text","timestamp"],"properties":{"text":{"type":"string"},\
    "timestamp":{"type":"string"}}}},\
    "tools_observed":{"type":"array","items":{"type":"object","additionalProperties":false,\
    "required":["name","used_for","what_was_seen","timestamp"],"properties":{\
    "name":{"type":"string"},"used_for":{"type":"string"},\
    "what_was_seen":{"type":"string"},"timestamp":{"type":"string"}}}}}}
    """

    // MARK: - Locating the CLI

    /// Where the `claude` launcher usually lives. A GUI app gets a bare PATH, so look by hand
    /// first and only then ask a login shell.
    static func locateClaude() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".local/bin/claude"),
            URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
            URL(fileURLWithPath: "/usr/local/bin/claude")
        ]
        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }

        // Last resort: ask a login shell where it is.
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-lc", "which claude"]
        let pipe = Pipe()
        shell.standardOutput = pipe
        shell.standardError = FileHandle.nullDevice
        do {
            try shell.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            shell.waitUntilExit()
            let path = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !path.isEmpty, FileManager.default.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        } catch {
            return nil
        }
        return nil
    }

    /// A neutral, app-owned working directory — `claude -p` loads CLAUDE.md / hooks / MCP config
    /// from wherever it is run, so never run it inside one of Chris's projects.
    static func workDirectory() -> URL {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Notetaker/work", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - The call

    /// Runs `claude -p` and hands back whatever came out of the `--json-schema` envelope.
    /// Shared by the Summary and by the Screen log so both use the same login, the same
    /// neutral working directory, and the same "did it actually work" checks.
    static func callClaude(arguments: [String],
                           stdinText: String?,
                           timeout: TimeInterval) async -> ClaudeOutcome {
        guard let executable = locateClaude() else {
            return .failure("Claude Code not found")
        }

        let began = Date()

        let raw: (status: Int32, out: String, err: String, timedOut: Bool)
        do {
            raw = try await run(executable: executable,
                                arguments: arguments,
                                stdinText: stdinText,
                                timeout: timeout)
        } catch {
            return .failure("Couldn't start Claude Code: \(error.localizedDescription)")
        }

        let seconds = Date().timeIntervalSince(began)

        if raw.timedOut {
            return .failure("Claude took longer than \(Int(timeout / 60)) minutes and was stopped.")
        }

        // The envelope is usually still present on failure; prefer its `result` text for the reason.
        let envelope = (try? JSONSerialization.jsonObject(with: Data(raw.out.utf8))) as? [String: Any]
        let subtype = envelope?["subtype"] as? String
        let resultText = envelope?["result"] as? String

        guard raw.status == 0, subtype == "success",
              let structured = envelope?["structured_output"],
              let data = try? JSONSerialization.data(withJSONObject: structured) else {
            let reason = [resultText, raw.err.trimmingCharacters(in: .whitespacesAndNewlines)]
                .compactMap { $0 }
                .first(where: { !$0.isEmpty })
                ?? "Claude Code exited with code \(raw.status) and nothing usable."
            return .failure(reason)
        }

        return .success(data, seconds: seconds)
    }

    /// The same launcher for a call that answers in plain text instead of a schema: the one
    /// brain lookup the Copilot makes at Start.
    static func callClaudeForText(arguments: [String],
                                  stdinText: String?,
                                  timeout: TimeInterval) async -> ClaudeTextOutcome {
        guard let executable = locateClaude() else {
            return .failure("Claude Code not found")
        }

        let began = Date()
        let raw: (status: Int32, out: String, err: String, timedOut: Bool)
        do {
            raw = try await run(executable: executable,
                                arguments: arguments,
                                stdinText: stdinText,
                                timeout: timeout)
        } catch {
            return .failure("Couldn't start Claude Code: \(error.localizedDescription)")
        }

        if raw.timedOut {
            return .failure("Claude took too long and was stopped.")
        }

        let envelope = (try? JSONSerialization.jsonObject(with: Data(raw.out.utf8))) as? [String: Any]
        let resultText = envelope?["result"] as? String

        guard raw.status == 0, envelope?["subtype"] as? String == "success",
              let answer = resultText, !answer.isEmpty else {
            let reason = [resultText, raw.err.trimmingCharacters(in: .whitespacesAndNewlines)]
                .compactMap { $0 }
                .first(where: { !$0.isEmpty })
                ?? "Claude Code exited with code \(raw.status) and nothing usable."
            return .failure(reason)
        }

        return .success(answer, seconds: Date().timeIntervalSince(began))
    }

    /// Runs `claude -p` with the transcript on stdin. Never throws; failures come back as text.
    /// When `screenLog` is there it is sent along too, and the answer carries "Tools observed".
    static func askClaude(transcript: String,
                          screenLog: String? = nil,
                          copilotNotAsked: [String]? = nil,
                          timeout: TimeInterval = 300) async -> SummaryOutcome {
        var prompt = systemPrompt
        var schema = jsonSchema
        var input = transcript
        if let screenLog, !screenLog.isEmpty {
            prompt += screensPromptAddition
            schema = jsonSchemaWithScreens
            input += "\n\n===== SCREEN LOG =====\n\n" + screenLog
        }
        if let copilotNotAsked, !copilotNotAsked.isEmpty {
            prompt += copilotPromptAddition
            input += "\n\n===== QUESTIONS CHRIS DID NOT GET TO =====\n\n"
                + copilotNotAsked.map { "- " + $0 }.joined(separator: "\n")
        }

        let arguments = [
            "-p",
            "--safe-mode",
            "--model", "sonnet",
            "--tools", "",
            "--disable-slash-commands",
            "--no-session-persistence",
            "--system-prompt", prompt,
            "--output-format", "json",
            "--json-schema", schema,
            "--max-turns", "3"
        ]

        switch await callClaude(arguments: arguments, stdinText: input, timeout: timeout) {
        case .failure(let reason):
            return .failure(reason)
        case .success(let data, let seconds):
            guard let summary = try? JSONDecoder().decode(MeetingSummary.self, from: data) else {
                return .failure("Claude returned a summary in an unexpected shape.")
            }
            return .success(summary, seconds: seconds)
        }
    }

    /// The subprocess itself. `stdinText` of `nil` closes stdin, which the CLI needs or it
    /// sits waiting three seconds for input that is never coming.
    private static func run(executable: URL,
                            arguments: [String],
                            stdinText: String?,
                            timeout: TimeInterval) async throws
        -> (status: Int32, out: String, err: String, timedOut: Bool) {

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = workDirectory()

        // A stray API key would silently turn a subscription call into a metered bill.
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "ANTHROPIC_API_KEY")
        environment.removeValue(forKey: "ANTHROPIC_AUTH_TOKEN")
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let needed = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "\(home)/.local/bin"]
        var pathParts = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for part in needed where !pathParts.contains(part) { pathParts.append(part) }
        environment["PATH"] = pathParts.joined(separator: ":")
        process.environment = environment

        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        if stdinText != nil {
            process.standardInput = stdin
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        process.standardOutput = stdout
        process.standardError = stderr

        try process.run()

        // Feed the text without deadlocking on a full pipe buffer. If Claude exits before
        // reading it all, the write fails with an error here (SIGPIPE is ignored at launch)
        // instead of throwing an Objective-C exception that would take the app down.
        if let stdinText {
            DispatchQueue.global(qos: .utility).async {
                let handle = stdin.fileHandleForWriting
                do {
                    try handle.write(contentsOf: Data(stdinText.utf8))
                } catch {
                    NSLog("Notetaker: Claude stopped reading its input early: %@", error.localizedDescription)
                }
                try? handle.close()
            }
        }

        let outBox = DataBox()
        let errBox = DataBox()
        let readers = DispatchGroup()
        readers.enter()
        DispatchQueue.global(qos: .utility).async {
            outBox.set(stdout.fileHandleForReading.readDataToEndOfFile())
            readers.leave()
        }
        readers.enter()
        DispatchQueue.global(qos: .utility).async {
            errBox.set(stderr.fileHandleForReading.readDataToEndOfFile())
            readers.leave()
        }

        // Ask politely first; if it is still there five seconds later, end it for good.
        let pid = process.processIdentifier
        let shutDown: @Sendable () -> Void = {
            guard process.isRunning else { return }
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
                if process.isRunning { kill(pid, SIGKILL) }
            }
        }

        let timedOut = Timeout()
        let watchdog = DispatchWorkItem {
            if process.isRunning {
                timedOut.trip()
                shutDown()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .utility).async {
                    process.waitUntilExit()
                    readers.wait()
                    continuation.resume()
                }
            }
        } onCancel: {
            shutDown()
        }
        watchdog.cancel()

        return (process.terminationStatus,
                String(data: outBox.value, encoding: .utf8) ?? "",
                String(data: errBox.value, encoding: .utf8) ?? "",
                timedOut.value)
    }

    // MARK: - Whole-folder job (used by the app and by `--summarize`)

    /// Summarize one Meeting folder. Writes `summary.md` + `summary.json` on success, or
    /// `summary-pending.json` on failure — the Transcript is never touched either way.
    @discardableResult
    static func summarize(folder: URL) async -> SummaryOutcome {
        let transcriptURL = folder.appendingPathComponent(MeetingFolder.transcriptFileName)
        guard let transcript = try? String(contentsOf: transcriptURL, encoding: .utf8) else {
            let outcome = SummaryOutcome.failure("There's no transcript.md in this Meeting folder.")
            writePending(folder: folder, error: "There's no transcript.md in this Meeting folder.")
            return outcome
        }

        // Nothing was said — there is nothing to summarize, and no point spending quota.
        if !transcriptHasSpeech(transcript) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(pendingFileName))
            MeetingMetadata.patch(at: folder.appendingPathComponent(MeetingFolder.metadataFileName), with: [
                "summary_engine": engineName,
                "summary_seconds": 0,
                "summary_status": "skipped-empty"
            ])
            return .skippedEmpty
        }

        // When this Meeting has a Screen log, hand it over too so the Summary can carry a
        // "Tools observed" section. Without one, nothing about the Summary changes.
        let screenLog = ScreenLogger.textForSummary(folder: folder)

        // When the Copilot ran, the questions Chris did not get to become open items too.
        // No `copilot.md` means nothing here changes at all.
        let notAsked = Copilot.notAskedForSummary(folder: folder)

        let outcome = await askClaude(transcript: transcript,
                                      screenLog: screenLog,
                                      copilotNotAsked: notAsked)

        switch outcome {
        case .success(let summary, let seconds):
            let markdown = render(summary, folder: folder)
            try? markdown.write(to: folder.appendingPathComponent(summaryFileName),
                                atomically: true, encoding: .utf8)
            if let data = try? JSONEncoder.pretty.encode(summary) {
                try? data.write(to: folder.appendingPathComponent(summaryJSONFileName), options: .atomic)
            }
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(pendingFileName))
            MeetingMetadata.patch(at: folder.appendingPathComponent(MeetingFolder.metadataFileName), with: [
                "summary_engine": engineName,
                "summary_seconds": round(seconds * 100) / 100,
                "summary_status": "done"
            ])
        case .failure(let reason):
            writePending(folder: folder, error: reason)
        case .skippedEmpty:
            break
        }

        return outcome
    }

    private static func writePending(folder: URL, error: String) {
        let payload: [String: Any] = [
            "error": error,
            "attempted_at": ISO8601DateFormatter().string(from: Date())
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload,
                                                  options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: folder.appendingPathComponent(pendingFileName), options: .atomic)
        }
        MeetingMetadata.patch(at: folder.appendingPathComponent(MeetingFolder.metadataFileName), with: [
            "summary_engine": engineName,
            "summary_status": "pending"
        ])
    }

    /// A Transcript with no `[hh:mm:ss] Speaker:` lines had no speech in it.
    static func transcriptHasSpeech(_ transcript: String) -> Bool {
        for line in transcript.split(separator: "\n") {
            if line.hasPrefix("["), line.contains("] \(NotetakerSettings.speakerName):") || line.contains("] Others:") {
                return true
            }
        }
        return false
    }

    // MARK: - Rendering summary.md

    static func render(_ summary: MeetingSummary, folder: URL) -> String {
        let facts = MeetingMetadata.read(folder: folder)

        var lines: [String] = []
        var heading = "# \(ScreenLogger.plain(summary.title))"
        if let when = facts.startedAtText { heading += ", \(when)" }
        if let duration = facts.duration { heading += " (\(TranscriptWriter.clock(duration)))" }
        lines.append(heading)
        lines.append("")

        lines.append("## Summary")
        if summary.summary.isEmpty {
            lines.append("- Nothing substantive was captured in this Meeting.")
        }
        for bullet in summary.summary {
            lines.append("- \(ScreenLogger.plain(bullet.text)) [\(bullet.timestamp)]")
        }
        lines.append("")

        lines.append("## Action items")
        if summary.action_items.isEmpty {
            lines.append("- None stated.")
        }
        for item in summary.action_items {
            // No em dashes: same rule as screen-log.md.
            lines.append("- **\(ScreenLogger.plain(item.owner))**: \(ScreenLogger.plain(item.what)), "
                         + "\(ScreenLogger.plain(item.when))  [\(item.timestamp)]")
        }
        lines.append("")

        if let tools = summary.tools_observed, !tools.isEmpty {
            lines.append("## Tools observed")
            for tool in tools {
                // No em dashes: same rule as screen-log.md.
                lines.append("- **\(ScreenLogger.plain(tool.name))**: "
                             + "\(ScreenLogger.plain(tool.used_for)), "
                             + "\(ScreenLogger.plain(tool.what_was_seen))"
                             + "  [\(tool.timestamp)]")
            }
            lines.append("")
        }

        lines.append("## Open questions / follow-ups")
        if summary.open_items.isEmpty {
            lines.append("- None.")
        }
        for item in summary.open_items {
            lines.append("- \(ScreenLogger.plain(item.text))  [\(item.timestamp)]")
        }
        lines.append("")

        lines.append("---")
        let audio = facts.audioFiles.isEmpty ? "none saved" : facts.audioFiles.joined(separator: ", ")
        var footer = "Transcript: \(MeetingFolder.transcriptFileName) · Audio: \(audio)"
        if FileManager.default.fileExists(
            atPath: folder.appendingPathComponent(MeetingFolder.screenLogFileName).path) {
            footer += " · Screen log: \(MeetingFolder.screenLogFileName)"
        }
        lines.append(footer)
        lines.append("")

        return lines.joined(separator: "\n")
    }

    // MARK: - Pending queue

    /// Every Meeting folder that still has a `summary-pending.json`, oldest first.
    static func pendingFolders() -> [URL] {
        let root = NotetakerSettings.meetingsRoot
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }

        return children
            .filter { url in
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                      isDirectory.boolValue else { return false }
                return FileManager.default.fileExists(
                    atPath: url.appendingPathComponent(pendingFileName).path)
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Turns a raw error into something Chris can act on.
    static func plainReason(_ error: String) -> String {
        let lowered = error.lowercased()
        if lowered.contains("login expired") || lowered.contains("please run /login") {
            return "summary pending — your Claude sign-in expired. Open Terminal, run claude, sign in."
        }
        if lowered.contains("limit") || lowered.contains("resets") {
            let trimmed = error.split(separator: "\n").first.map(String.init) ?? error
            return "summary pending — Claude usage limit: \(trimmed)"
        }
        if lowered.contains("not found") {
            return "summary pending — Claude Code wasn't found on this Mac."
        }
        return "summary pending"
    }
}

// MARK: - meeting.json helpers

enum MeetingMetadata {

    struct Facts {
        var startedAtText: String?
        var duration: TimeInterval?
        var audioFiles: [String]
    }

    /// Merge extra keys into an existing `meeting.json` without disturbing what's there.
    static func patch(at url: URL, with extras: [String: Any]) {
        var payload: [String: Any] = [:]
        if let data = try? Data(contentsOf: url),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            payload = existing
        }
        for (key, value) in extras { payload[key] = value }
        if let data = try? JSONSerialization.data(withJSONObject: payload,
                                                  options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Add one line to `meeting.json`'s "problems" list, keeping what is already there.
    static func appendProblem(_ problem: String, at url: URL) {
        var existing: [String] = []
        if let data = try? Data(contentsOf: url),
           let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            existing = (payload["problems"] as? [String]) ?? []
        }
        guard !existing.contains(problem) else { return }
        patch(at: url, with: ["problems": existing + [problem]])
    }

    static func read(folder: URL) -> Facts {
        var facts = Facts(startedAtText: nil, duration: nil, audioFiles: [])

        let url = folder.appendingPathComponent(MeetingFolder.metadataFileName)
        if let data = try? Data(contentsOf: url),
           let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let started = payload["startedAt"] as? String,
               let date = ISO8601DateFormatter().date(from: started) {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "yyyy-MM-dd HH:mm"
                facts.startedAtText = formatter.string(from: date)
            }
            facts.duration = payload["durationSeconds"] as? Double
            facts.audioFiles = (payload["files"] as? [String]) ?? []
        }

        if facts.audioFiles.isEmpty {
            for name in MeetingFolder.allAudioFileNames
            where FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) {
                facts.audioFiles.append(name)
            }
        }
        if facts.startedAtText == nil {
            facts.startedAtText = folder.lastPathComponent
        }
        return facts
    }

    /// The title shown in the app and the notification: the summary's own title if there is one.
    static func title(forFolder folder: URL) -> String {
        let url = folder.appendingPathComponent(Summarizer.summaryJSONFileName)
        if let data = try? Data(contentsOf: url),
           let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let title = payload["title"] as? String, !title.isEmpty {
            return title
        }
        return folder.lastPathComponent
    }
}

// MARK: - Small thread-safe boxes for the subprocess plumbing

private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()
    var value: Data {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
    func set(_ data: Data) {
        lock.lock(); storage = data; lock.unlock()
    }
}

private final class Timeout: @unchecked Sendable {
    private let lock = NSLock()
    private var tripped = false
    var value: Bool {
        lock.lock(); defer { lock.unlock() }
        return tripped
    }
    func trip() {
        lock.lock(); tripped = true; lock.unlock()
    }
}

extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
