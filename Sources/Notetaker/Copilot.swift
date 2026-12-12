import Foundation

// =============================================================================
//  Copilot — the live helper that listens to a Meeting and puts Suggestions in
//  front of Chris privately during the call.
// =============================================================================
//
//  This file is the thinking half: what the Copilot reads (Playbook, Prospect
//  context, rolling transcript), what it asks Claude for, and what it writes to
//  `copilot.md` at Stop. The panel and the loop that drives it live in
//  `CopilotPanel.swift` and `CopilotLoop.swift`.
//
//  Nothing in here can stop a Meeting being recorded. Every failure is either a
//  dropped tick or a line in the panel footer.
//

// MARK: - The three kinds of Suggestion

enum CopilotKind: String, Codable, Sendable, CaseIterable {
    case ask
    case probe
    case conflict

    /// The word on the pill.
    var label: String {
        switch self {
        case .ask: return "Ask"
        case .probe: return "Probe"
        case .conflict: return "Conflict"
        }
    }
}

/// One line the Copilot puts in front of Chris.
struct CopilotSuggestion: Identifiable, Equatable, Sendable {
    let id: String
    let kind: CopilotKind
    /// One line, the thing to say.
    let text: String
    /// One sentence of context, shown only when the panel is expanded.
    let why: String
    /// How far into the Meeting this Suggestion appeared.
    var bornAtElapsed: TimeInterval
    /// How far into the Meeting Chris asked it, if he did.
    var askedAtElapsed: TimeInterval?
    /// True once it is on its way off the panel (asked, or aged out).
    var isLeaving: Bool = false
    /// True once it has been on the panel for five minutes without being asked.
    var agedOut: Bool = false

    var isAsked: Bool { askedAtElapsed != nil }
}

// MARK: - The shape Claude must return

struct CopilotReply: Codable {
    struct Item: Codable {
        let kind: String
        let text: String
        let why: String
    }
    let suggestions: [Item]
    /// The ids of Suggestions already on the panel that the transcript shows Chris has now asked.
    let asked_ids: [String]
}

/// What one tick came back with.
enum CopilotTickOutcome {
    case answered(CopilotReply, seconds: Double)
    /// Something went wrong and this tick is simply dropped.
    case dropped(String)
    /// Claude will not answer again this Meeting: usage limit or sign-in.
    case stopForGood(CopilotStopReason, String)
}

enum CopilotStopReason: Equatable {
    case usageLimit
    case signIn
}

// MARK: - The Copilot's own files and prompts

enum Copilot {

    static let fileName = "copilot.md"
    static let prospectContextFileName = "prospect-context.md"

    /// Every 90 seconds, and only if enough was said.
    static let tickInterval: TimeInterval = 90
    /// The tick is skipped unless the rolling transcript grew by at least this many words.
    static let newWordsNeeded = 40
    /// A tick that has not answered in this long is already stale.
    static let tickTimeout: TimeInterval = 45
    /// How much of the transcript goes to Claude each tick.
    static let transcriptMinutes: Double = 10
    /// A Suggestion left alone this long moves to Not asked.
    static let lifetime: TimeInterval = 300
    /// The Copilot never runs longer than this, whatever happens.
    static let maximumMeetingLength: TimeInterval = 3 * 60 * 60
    /// The panel never shows more than this many lines at once.
    static let maximumOnPanel = 3

    // MARK: - The Playbook

    /// Where Chris writes and edits his own discovery questions.
    static var playbookURL: URL? {
        NotetakerSettings.playbookURL
    }

    /// What the panel footer says when the Playbook file is not there.
    static var missingPlaybookNote: String { "No playbook found at \(NotetakerSettings.playbookDisplayPath)" }

    /// The two lines the Copilot falls back to when Chris has no Playbook file yet.
    static var fallbackPlaybook: String { """
    \(NotetakerSettings.speakerName) is running a discovery call to find out how this business really works and where \
    it is losing time or money.
    Listen for the question he has not asked yet, any claim worth digging into, and anything \
    that does not line up with what he already knows.
    """ }

    /// Read the Playbook at Record. Missing file is fine: the Copilot still runs.
    static func readPlaybook() -> (text: String, found: Bool) {
        guard let url = playbookURL,
              let text = try? String(contentsOf: url, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (fallbackPlaybook, false)
        }
        return (text, true)
    }

    // MARK: - Prospect context

    /// Any notes Chris dropped in the Meeting folder before Record, other than the app's
    /// own files. Read once at Record and carried for the whole Meeting.
    static func droppedNotes(in folder: URL) -> String {
        let ours: Set<String> = [
            MeetingFolder.transcriptFileName,
            MeetingFolder.screenLogFileName,
            Summarizer.summaryFileName,
            fileName,
            prospectContextFileName,
            "live-transcript.md"
        ]
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return "" }

        var pieces: [String] = []
        for url in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = url.lastPathComponent
            guard ["md", "txt"].contains(url.pathExtension.lowercased()), !ours.contains(name) else {
                continue
            }
            guard let text = try? String(contentsOf: url, encoding: .utf8),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            pieces.append("From \(name):\n\(text)")
        }
        return pieces.joined(separator: "\n\n")
    }

    /// The one question the brain lookup asks at Start.
    static func brainQuestion(withWhom: String) -> String {
        """
        Search my second brain for everything known about this organisation and person: \
        "\(withWhom)".

        Run search_thoughts more than once if it helps: once on the organisation name, once \
        on the person's name, and once on anything else in that string that looks like a \
        company or a role.

        Then write me a plain briefing in Markdown, under 400 words, with only what the brain \
        actually returned. Cover: who they are and what the organisation does, our history \
        with them, anything they have said they want or are worried about, money or timing \
        already discussed, other people involved, and anything I promised them. Quote numbers, \
        dates and names exactly as the brain has them. If the brain knows nothing about them, \
        say exactly that in one line and stop. Never invent a fact and never guess.
        """
    }

    /// Writes the tiny MCP config the brain lookup needs into the app's own working
    /// directory, built from `claude mcp get second-brain`. Chris's own config files are
    /// only ever read through the CLI, never opened or edited.
    static func writeBrainMCPConfig() -> URL? {
        guard let url = secondBrainServerURL() else { return nil }
        let payload: [String: Any] = [
            "mcpServers": [
                "second-brain": ["type": "http", "url": url]
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload,
                                                     options: [.sortedKeys]) else { return nil }
        let file = Summarizer.workDirectory().appendingPathComponent("copilot-mcp.json")
        do {
            try data.write(to: file, options: .atomic)
            // The address carries a key, so keep it readable by Chris only.
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: file.path)
            return file
        } catch {
            return nil
        }
    }

    /// Ask the CLI where the second-brain server lives. Nothing is written to Chris's config.
    private static func secondBrainServerURL() -> String? {
        guard let executable = Summarizer.locateClaude() else { return nil }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["mcp", "get", "second-brain"]
        process.currentDirectoryURL = Summarizer.workDirectory()
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8) else { return nil }

        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("URL:") else { continue }
            let value = trimmed.dropFirst("URL:".count).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("http") { return value }
        }
        return nil
    }

    /// The one brain lookup at Start. Runs off to the side: Record never waits for it.
    /// Writes `prospect-context.md` into the Meeting folder and hands back its text.
    static func fetchProspectContext(withWhom: String, folder: URL) async -> String? {
        guard let config = writeBrainMCPConfig() else { return nil }

        // Safe mode blocks MCP servers, so this one call runs without it. It is still
        // pinned to one config file, one tool, and no settings of Chris's own.
        let arguments = [
            "-p",
            "--strict-mcp-config",
            "--mcp-config", config.path,
            "--setting-sources", "",
            "--allowedTools", "mcp__second-brain__search_thoughts",
            "--model", "sonnet",
            "--disable-slash-commands",
            "--no-session-persistence",
            "--output-format", "json",
            "--max-turns", "8"
        ]

        let outcome = await Summarizer.callClaudeForText(arguments: arguments,
                                                        stdinText: brainQuestion(withWhom: withWhom),
                                                        timeout: 120)
        guard case .success(let answer, _) = outcome else { return nil }
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        let markdown = "# What we know about \(withWhom)\n\n" + text + "\n"
        try? markdown.write(to: folder.appendingPathComponent(prospectContextFileName),
                            atomically: true, encoding: .utf8)
        return text
    }

    // MARK: - The tick

    /// Everything that does not change during the Meeting. Goes in `--system-prompt`, where
    /// Claude Code caches it, so every tick after the first reads it instead of sending it.
    static func systemPrompt(playbook: String, prospectContext: String?, notes: String) -> String {
        var prompt = """
        You are a private discovery copilot sitting beside \(NotetakerSettings.speakerName) during a live sales \
        call. \(NotetakerSettings.speakerName) is the only person who can see you. You never speak in the meeting and \
        nothing you write is shown to anyone else.

        You are given the last few minutes of a live transcript. Speakers are labelled \
        "\(NotetakerSettings.speakerName)" and "Others". The text is machine written and a little rough, and the last \
        sentence spoken is usually not in it yet. Work with what is there.

        Return up to 3 suggestions, best first, each one of these kinds:
        ask: a question from the playbook below that fits right now and \(NotetakerSettings.speakerName) has not asked yet.
        probe: something the other side just claimed that is worth digging into.
        conflict: something said now that does not line up with what we already knew.

        Rules:
        1. text is one short line \(NotetakerSettings.speakerName) could say out loud, 20 words or fewer, in his own \
        plain voice. No preamble, no "you could ask".
        2. why is one sentence saying what makes it worth doing now. Quote the words that \
        triggered it when you can.
        3. Never repeat a suggestion that is already on the panel or already asked. Those are \
        listed for you.
        4. Return fewer than 3, or none at all, when nothing is genuinely worth saying. An \
        empty list is a good answer during small talk.
        5. Only raise a conflict when it really contradicts the notes given below, never on a \
        hunch.
        6. Never invent a name, a number or a date. Never coach \(NotetakerSettings.speakerName) on tone or confidence.
        7. Use plain words. Do not use dashes as punctuation.

        Also return asked_ids: the ids of the suggestions listed as already on the panel that \
        the transcript shows \(NotetakerSettings.speakerName) has now asked in his own words. Only list one when he \
        clearly asked it. When in doubt, leave it out.

        ===== PLAYBOOK: THE QUESTIONS CHRIS MEANS TO ASK =====

        \(playbook)
        """

        if let prospectContext, !prospectContext.isEmpty {
            prompt += """


            ===== WHAT WE ALREADY KNOW ABOUT THEM =====

            \(prospectContext)
            """
        }

        if !notes.isEmpty {
            prompt += """


            ===== NOTES CHRIS LEFT IN THE MEETING FOLDER =====

            \(notes)
            """
        }

        return prompt
    }

    static let jsonSchema = """
    {"$schema":"http://json-schema.org/draft-07/schema#","type":"object",\
    "additionalProperties":false,"required":["suggestions","asked_ids"],"properties":{\
    "suggestions":{"type":"array","maxItems":3,"items":{"type":"object",\
    "additionalProperties":false,"required":["kind","text","why"],"properties":{\
    "kind":{"type":"string","enum":["ask","probe","conflict"]},\
    "text":{"type":"string"},"why":{"type":"string"}}}},\
    "asked_ids":{"type":"array","items":{"type":"string"}}}}
    """

    /// What goes on stdin: the only thing that changes between ticks.
    static func tickInput(transcript: String,
                          onPanel: [CopilotSuggestion],
                          alreadyAsked: [CopilotSuggestion]) -> String {
        var input = "===== THE LAST FEW MINUTES OF THE CALL =====\n\n"
        input += transcript.isEmpty ? "(nothing has been said yet)" : transcript

        input += "\n\n===== ALREADY ON THE PANEL =====\n\n"
        if onPanel.isEmpty {
            input += "(nothing)"
        } else {
            for item in onPanel {
                input += "[\(item.id)] \(item.kind.label): \(item.text)\n"
            }
        }

        input += "\n===== ALREADY ASKED OR PASSED OVER =====\n\n"
        if alreadyAsked.isEmpty {
            input += "(nothing)"
        } else {
            for item in alreadyAsked {
                input += "\(item.kind.label): \(item.text)\n"
            }
        }
        return input
    }

    /// One tick. Stateless on purpose: nothing carries over between calls, so a crashed
    /// tick can never poison the next one.
    static func tick(systemPrompt: String,
                     transcript: String,
                     onPanel: [CopilotSuggestion],
                     alreadyAsked: [CopilotSuggestion]) async -> CopilotTickOutcome {
        let arguments = [
            "-p",
            "--safe-mode",
            "--model", "sonnet",
            "--tools", "",
            "--disable-slash-commands",
            "--no-session-persistence",
            "--system-prompt", systemPrompt,
            "--output-format", "json",
            "--json-schema", jsonSchema,
            "--max-turns", "2"
        ]

        let input = tickInput(transcript: transcript, onPanel: onPanel, alreadyAsked: alreadyAsked)

        switch await Summarizer.callClaude(arguments: arguments,
                                           stdinText: input,
                                           timeout: tickTimeout) {
        case .failure(let reason):
            if let stop = stopReason(reason) {
                return .stopForGood(stop, reason)
            }
            return .dropped(reason)
        case .success(let data, let seconds):
            guard let reply = try? JSONDecoder().decode(CopilotReply.self, from: data) else {
                return .dropped("Claude answered in an unexpected shape.")
            }
            return .answered(reply, seconds: seconds)
        }
    }

    /// The two failures that end the Copilot for the rest of the Meeting. Same wording the
    /// Summary already classifies on.
    static func stopReason(_ error: String) -> CopilotStopReason? {
        let lowered = error.lowercased()
        if lowered.contains("login expired") || lowered.contains("please run /login") {
            return .signIn
        }
        if lowered.contains("hit your") && lowered.contains("limit") { return .usageLimit }
        if lowered.contains("usage limit") || lowered.contains("session limit") { return .usageLimit }
        if lowered.contains("limit") && lowered.contains("resets") { return .usageLimit }
        return nil
    }

    // MARK: - Housekeeping on the answers

    /// Two Suggestions are the same thing if their words are the same once tidied up.
    static func fingerprint(_ text: String) -> String {
        let lowered = text.lowercased()
        let letters = lowered.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : " "
        }
        return String(letters).split(separator: " ").joined(separator: " ")
    }

    /// Strip anything that reads like machine writing out of a line Claude wrote.
    static func plain(_ text: String) -> String {
        ScreenLogger.plain(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - copilot.md

    /// What the Meeting folder gets at Stop.
    static func render(asked: [CopilotSuggestion],
                       notAsked: [CopilotSuggestion],
                       stoppedBecause: String?,
                       playbookFound: Bool) -> String {
        var lines: [String] = ["# Copilot", ""]

        lines.append("## Asked")
        if asked.isEmpty {
            lines.append("- None.")
        }
        for item in asked.sorted(by: { ($0.askedAtElapsed ?? 0) < ($1.askedAtElapsed ?? 0) }) {
            let when = TranscriptWriter.timestamp(item.askedAtElapsed ?? item.bornAtElapsed)
            lines.append("- \(plain(item.text))  [\(when)]")
        }
        lines.append("")

        // Everything that scrolled off unasked, written so it can go straight into the
        // follow-up email without being rewritten.
        let openQuestions = notAsked.filter { $0.kind == .ask }
        lines.append("## Not asked")
        if openQuestions.isEmpty {
            lines.append("- None.")
        }
        for item in openQuestions {
            lines.append("- \(followUpLine(item))")
        }
        lines.append("")

        let claims = notAsked.filter { $0.kind != .ask }
        lines.append("## Claims to verify")
        if claims.isEmpty {
            lines.append("- None.")
        }
        for item in claims {
            lines.append("- \(plain(item.text)) (\(plain(item.why)))")
        }
        lines.append("")

        if let stoppedBecause {
            lines.append("---")
            lines.append(stoppedBecause)
            lines.append("")
        }
        if !playbookFound {
            lines.append("---")
            lines.append(missingPlaybookNote + ", so the Copilot ran on its own general questions.")
            lines.append("")
        }

        return lines.joined(separator: "\n")
    }

    /// A Not asked line, phrased ready to paste into the follow-up email.
    static func followUpLine(_ item: CopilotSuggestion) -> String {
        var text = plain(item.text)
        guard !text.isEmpty else { return text }
        if !text.hasSuffix("?") && !text.hasSuffix(".") { text += "?" }
        let opened = text.prefix(1).uppercased() + text.dropFirst()
        return "Something I did not get to on the call: " + opened
    }

    /// The Not asked list, read back out of `copilot.md` so the Summary can include it.
    /// Returns nothing at all when there is no `copilot.md`, so nothing about the Summary
    /// changes for a Meeting that had no Copilot.
    static func notAskedForSummary(folder: URL) -> [String]? {
        let url = folder.appendingPathComponent(fileName)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }

        var items: [String] = []
        var inside = false
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line.hasPrefix("## ") {
                inside = line == "## Not asked"
                continue
            }
            guard inside, line.hasPrefix("- ") else { continue }
            let item = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            if item.isEmpty || item == "None." { continue }
            items.append(item)
        }
        return items.isEmpty ? nil : items
    }
}
