import Foundation

/// `--copilottest <Meeting folder>`: run the Copilot's own loop logic over a Transcript
/// that was already recorded, on a fake clock, and print what it would have shown.
///
/// The clock is fake and the gating is real: the same 90 second cadence, the same 40 new
/// words, the same 10 minute window, the same prompts and the same `claude -p` calls. Only
/// the waiting is skipped, and the run stops after three ticks so a test never costs much.
enum CopilotReplay {

    /// How many real Claude calls a test run is allowed to make.
    static let maximumTicks = 3

    /// One line of a finished Transcript.
    private struct Line {
        let start: TimeInterval
        let speaker: String
        let text: String
        let words: Int
    }

    static func run(folder: URL, log: @escaping (String) -> Void) async -> Int32 {
        let transcriptURL = folder.appendingPathComponent(MeetingFolder.transcriptFileName)
        guard let raw = try? String(contentsOf: transcriptURL, encoding: .utf8) else {
            log("There's no transcript.md in \(folder.lastPathComponent).")
            return 2
        }

        let lines = parse(raw)
        guard !lines.isEmpty else {
            log("No speech in that Transcript, so there is nothing for the Copilot to do.")
            return 1
        }

        let book = Copilot.readPlaybook()
        log("Meeting: \(folder.lastPathComponent)")
        log("Transcript: \(lines.count) turns, "
            + TranscriptWriter.clock(lines.last?.start ?? 0) + " long.")
        log(book.found
            ? "Playbook: " + NotetakerSettings.playbookDisplayPath
            : "Playbook: " + Copilot.missingPlaybookNote)

        // The same context the real Copilot would have had, minus the brain lookup: a test
        // run never spends a Claude call on the second brain.
        let existingContext = try? String(
            contentsOf: folder.appendingPathComponent(Copilot.prospectContextFileName),
            encoding: .utf8)
        if existingContext != nil { log("Prospect context: prospect-context.md") }
        let notes = Copilot.droppedNotes(in: folder)

        let prompt = Copilot.systemPrompt(playbook: book.text,
                                          prospectContext: existingContext,
                                          notes: notes)

        var onPanel: [CopilotSuggestion] = []
        var history: [CopilotSuggestion] = []
        var nextID = 1
        var wordsAtLastTick = 0
        var ticksRun = 0
        var clock = Copilot.tickInterval
        let end = (lines.last?.start ?? 0) + Copilot.tickInterval

        while clock <= end, ticksRun < maximumTicks {
            let said = lines.filter { $0.start <= clock }
            let wordsSoFar = said.reduce(0) { $0 + $1.words }
            guard wordsSoFar - wordsAtLastTick >= Copilot.newWordsNeeded else {
                clock += Copilot.tickInterval
                continue
            }

            let window = said.filter { $0.start >= clock - Copilot.transcriptMinutes * 60 }
            let text = window
                .map { "[\(TranscriptWriter.timestamp($0.start))] \($0.speaker): \($0.text)" }
                .joined(separator: "\n")

            ticksRun += 1
            log("")
            log("--- Tick \(ticksRun) at \(TranscriptWriter.clock(clock)) into the meeting"
                + " (\(window.count) turns, \(wordsSoFar - wordsAtLastTick) new words) ---")

            let began = Date()
            let outcome = await Copilot.tick(systemPrompt: prompt,
                                             transcript: text,
                                             onPanel: onPanel,
                                             alreadyAsked: history)
            let took = Date().timeIntervalSince(began)
            wordsAtLastTick = wordsSoFar

            switch outcome {
            case .dropped(let reason):
                log(String(format: "Tick dropped after %.1fs: ", took) + reason)
            case .stopForGood(let reason, let detail):
                log(String(format: "Copilot stopped after %.1fs: ", took)
                    + (reason == .usageLimit ? "Claude usage limit. " : "sign in to Claude. ")
                    + detail)
                return 1
            case .answered(let reply, _):
                log(String(format: "Answered in %.1fs.", took))

                for id in reply.asked_ids {
                    guard let index = onPanel.firstIndex(where: { $0.id == id }) else { continue }
                    var item = onPanel.remove(at: index)
                    item.askedAtElapsed = clock
                    history.insert(item, at: 0)
                    log("  [asked] \(item.text)")
                }

                var seen = Set((onPanel + history).map { Copilot.fingerprint($0.text) })
                if reply.suggestions.isEmpty { log("  (nothing worth saying)") }
                for item in reply.suggestions {
                    let clean = Copilot.plain(item.text)
                    guard !clean.isEmpty,
                          let kind = CopilotKind(rawValue: item.kind.lowercased()) else { continue }
                    let key = Copilot.fingerprint(clean)
                    guard !seen.contains(key) else {
                        log("  (repeat, skipped) \(clean)")
                        continue
                    }
                    seen.insert(key)
                    let suggestion = CopilotSuggestion(id: "s\(nextID)",
                                                       kind: kind,
                                                       text: clean,
                                                       why: Copilot.plain(item.why),
                                                       bornAtElapsed: clock)
                    nextID += 1
                    onPanel.append(suggestion)
                    log("  \(kind.label): \(clean)")
                    log("     why: \(suggestion.why)")
                }

                // Same as the panel: only three at a time, oldest steps off as Not asked.
                while onPanel.count > Copilot.maximumOnPanel {
                    var oldest = onPanel.removeFirst()
                    oldest.agedOut = true
                    history.insert(oldest, at: 0)
                }
            }

            clock += Copilot.tickInterval
        }

        log("")
        if ticksRun == 0 {
            log("Nothing was said quickly enough to trip a tick.")
            return 0
        }
        log("Ran \(ticksRun) tick\(ticksRun == 1 ? "" : "s"). "
            + "On the panel at the end: \(onPanel.count). Already covered: \(history.count).")
        return 0
    }

    /// Pull `[hh:mm:ss] Speaker: text` lines out of a finished Transcript.
    private static func parse(_ transcript: String) -> [Line] {
        var lines: [Line] = []
        for raw in transcript.split(separator: "\n") {
            let line = String(raw)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let clock = String(line[line.index(after: line.startIndex)..<close])
            let parts = clock.split(separator: ":").compactMap { Double($0) }
            guard parts.count == 3 else { continue }
            let start = parts[0] * 3600 + parts[1] * 60 + parts[2]

            let rest = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
            guard let colon = rest.firstIndex(of: ":") else { continue }
            let speaker = String(rest[rest.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
            let text = String(rest[rest.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            lines.append(Line(start: start,
                              speaker: speaker,
                              text: text,
                              words: text.split(separator: " ").count))
        }
        return lines
    }
}
