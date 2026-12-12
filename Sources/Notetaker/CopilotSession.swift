import Foundation
import AppKit
import SwiftUI

/// What the panel footer is saying right now.
enum CopilotFooter: Equatable {
    case listening
    case thinking
    case pausedLimit
    case pausedSignIn
    case offNoLiveText

    var text: String {
        switch self {
        case .listening: return "Listening"
        case .thinking: return "Thinking..."
        case .pausedLimit: return "Paused: Claude limit reached"
        case .pausedSignIn: return "Paused: sign in to Claude"
        case .offNoLiveText: return "Copilot off: live text unavailable"
        }
    }

    /// The dot goes dim once the Copilot has stopped for the rest of the Meeting.
    var isRunning: Bool { self == .listening || self == .thinking }
}

/// One Meeting's worth of Copilot: the loop, what the panel is showing, and `copilot.md`.
///
/// Everything here is advisory. A failure drops a tick, or at worst stops the Copilot for
/// the rest of the Meeting. The recording, the Transcript and the Summary never notice.
@MainActor
final class CopilotSession: ObservableObject {

    // MARK: - What the panel shows

    /// Up to three Suggestions, oldest first.
    @Published private(set) var suggestions: [CopilotSuggestion] = []
    /// Everything asked or aged out, newest first, for the expanded panel's history.
    @Published private(set) var history: [CopilotSuggestion] = []
    @Published private(set) var footer: CopilotFooter = .listening
    @Published private(set) var isExpanded = false
    /// True when Chris has no `Discovery Playbook.md`, so the panel can say so.
    @Published private(set) var playbookIsMissing = false

    /// `--selftest --snapshot` only: made-up lines so the panel can be drawn off screen.
    func loadSnapshotDemo(expanded: Bool) {
        func make(_ id: String, _ kind: CopilotKind, _ text: String, _ why: String, asked: Bool = false) -> CopilotSuggestion {
            var item = CopilotSuggestion(id: id, kind: kind, text: text, why: why, bornAtElapsed: 0)
            if asked { item.askedAtElapsed = 60 }
            return item
        }
        suggestions = [
            make("1", .ask, "How many front-desk staff handle scheduling today?", "They mentioned missed calls twice."),
            make("2", .probe, "What happens to a patient who calls after 5 pm?", "Hours came up but not the after-hours flow."),
            make("3", .conflict, "Earlier: two locations. Now: three. Which is right?", "Acme Dental gave both numbers."),
        ]
        history = [
            make("0", .ask, "Who decides on new software?", "", asked: true),
            make("h", .probe, "How are no-shows tracked now?", ""),
        ]
        footer = .listening
        isExpanded = expanded
    }

    // MARK: - Inside

    private var folder: URL?
    private var startedAt = Date()
    private var playbook = Copilot.fallbackPlaybook
    private var prospectContext: String?
    private var droppedNotes = ""
    private var loop: Task<Void, Never>?
    private var contextFetch: Task<Void, Never>?
    private var ageTimer: Timer?
    private var nextID = 1
    private var consecutiveFailures = 0
    /// One line for `copilot.md` when the Copilot gave up early.
    private var stoppedBecause: String?
    private var panel: CopilotPanelController?
    private(set) var isRunning = false

    var elapsed: TimeInterval { Date().timeIntervalSince(startedAt) }

    // MARK: - Start

    /// Called at Record when the Copilot switch is on. Reads the Playbook, kicks the brain
    /// lookup off to the side, opens the panel, and starts ticking.
    func start(folder: URL,
               withWhom: String?,
               rolling: RollingTranscript,
               liveTextIsAvailable: @escaping @MainActor () -> Bool,
               nextTo window: NSWindow?) {
        stopLoops()

        self.folder = folder
        startedAt = Date()
        suggestions = []
        history = []
        footer = .listening
        isExpanded = false
        nextID = 1
        consecutiveFailures = 0
        stoppedBecause = nil
        prospectContext = nil
        isRunning = true

        let book = Copilot.readPlaybook()
        playbook = book.text
        playbookIsMissing = !book.found && NotetakerSettings.playbookIsExpected
        droppedNotes = Copilot.droppedNotes(in: folder)

        // The brain lookup runs off to the side. Record never waits for it, and the Copilot
        // simply starts using it on the first tick after it lands.
        if let withWhom, !withWhom.isEmpty {
            contextFetch = Task { [weak self] in
                let text = await Copilot.fetchProspectContext(withWhom: withWhom, folder: folder)
                await MainActor.run { self?.prospectContext = text }
            }
        }

        let controller = CopilotPanelController(session: self)
        controller.show(nextTo: window)
        panel = controller

        ageTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.retireOldLines() }
        }

        loop = Task { [weak self] in
            await self?.run(rolling: rolling, liveTextIsAvailable: liveTextIsAvailable)
        }
    }

    // MARK: - The loop

    private func run(rolling: RollingTranscript,
                     liveTextIsAvailable: @MainActor () -> Bool) async {
        var mark = await rolling.mark()

        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(Copilot.tickInterval))
            guard !Task.isCancelled, isRunning else { return }

            guard elapsed < Copilot.maximumMeetingLength else {
                stoppedBecause = "The Copilot stops after three hours, so it was off for the rest of this Meeting."
                footer = .listening
                isRunning = false
                return
            }

            guard liveTextIsAvailable() else {
                footer = .offNoLiveText
                stoppedBecause = "Live text stopped part way through, so the Copilot had nothing to listen to."
                isRunning = false
                return
            }

            // Nothing new was said, so there is nothing to think about and nothing to spend.
            guard await rolling.wordsAdded(since: mark) >= Copilot.newWordsNeeded else { continue }

            let transcript = await rolling.recentText(minutes: Copilot.transcriptMinutes)
            let prompt = Copilot.systemPrompt(playbook: playbook,
                                              prospectContext: prospectContext,
                                              notes: droppedNotes)
            let onPanel = suggestions.filter { !$0.isLeaving }
            let asked = history

            footer = .thinking
            let outcome = await Copilot.tick(systemPrompt: prompt,
                                             transcript: transcript,
                                             onPanel: onPanel,
                                             alreadyAsked: asked)
            mark = await rolling.mark()
            guard !Task.isCancelled, isRunning else { return }

            switch outcome {
            case .answered(let reply, _):
                consecutiveFailures = 0
                footer = .listening
                apply(reply)
            case .dropped:
                consecutiveFailures += 1
                footer = .listening
                if consecutiveFailures >= 2 {
                    stoppedBecause = "The Copilot stopped after two ticks in a row could not be answered."
                    isRunning = false
                    return
                }
            case .stopForGood(let reason, let detail):
                switch reason {
                case .usageLimit:
                    footer = .pausedLimit
                    stoppedBecause = "The Copilot stopped: Claude usage limit. "
                        + (detail.split(separator: "\n").first.map(String.init) ?? "")
                case .signIn:
                    footer = .pausedSignIn
                    stoppedBecause = "The Copilot stopped: the Claude sign-in had expired."
                }
                isRunning = false
                return
            }
        }
    }

    /// Fold one answer into the panel: mark what Chris has now asked, add what is new.
    private func apply(_ reply: CopilotReply) {
        for id in reply.asked_ids {
            markAsked(id)
        }

        var seen = Set(suggestions.map { Copilot.fingerprint($0.text) })
        seen.formUnion(history.map { Copilot.fingerprint($0.text) })

        for item in reply.suggestions {
            let text = Copilot.plain(item.text)
            guard !text.isEmpty, let kind = CopilotKind(rawValue: item.kind.lowercased()) else {
                continue
            }
            let key = Copilot.fingerprint(text)
            guard !key.isEmpty, !seen.contains(key) else { continue }
            seen.insert(key)

            let suggestion = CopilotSuggestion(id: "s\(nextID)",
                                               kind: kind,
                                               text: text,
                                               why: Copilot.plain(item.why),
                                               bornAtElapsed: elapsed)
            nextID += 1
            withAnimation(.easeOut(duration: 0.3)) {
                suggestions.append(suggestion)
            }
        }

        // The panel only ever holds three. The oldest steps off as Not asked.
        while suggestions.filter({ !$0.isLeaving }).count > Copilot.maximumOnPanel,
              let oldest = suggestions.first(where: { !$0.isLeaving }) {
            retire(oldest.id, agedOut: true)
        }
    }

    // MARK: - Asked, and ageing out

    /// Chris tapped a line, or the transcript showed he asked it. Green check, then it fades.
    func markAsked(_ id: String) {
        guard let index = suggestions.firstIndex(where: { $0.id == id }),
              !suggestions[index].isAsked, !suggestions[index].isLeaving else { return }
        suggestions[index].askedAtElapsed = elapsed
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            await MainActor.run { self?.retire(id, agedOut: false) }
        }
    }

    /// Anything that has been sitting there five minutes moves to Not asked.
    private func retireOldLines() {
        let now = elapsed
        for line in suggestions where !line.isLeaving && !line.isAsked {
            if now - line.bornAtElapsed >= Copilot.lifetime {
                retire(line.id, agedOut: true)
            }
        }
    }

    /// Fade a line off the panel and put it in the history.
    private func retire(_ id: String, agedOut: Bool) {
        guard let index = suggestions.firstIndex(where: { $0.id == id }),
              !suggestions[index].isLeaving else { return }
        suggestions[index].agedOut = agedOut && !suggestions[index].isAsked
        withAnimation(.easeInOut(duration: 0.5)) {
            suggestions[index].isLeaving = true
        }
        let finished = suggestions[index]
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            await MainActor.run {
                guard let self else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    self.suggestions.removeAll { $0.id == id }
                }
                self.history.insert(finished, at: 0)
            }
        }
    }

    // MARK: - Stop

    /// The header (or the little arrow) opens the panel out to show a sentence of context
    /// under each line, plus the history. The window follows the content's height on its
    /// own (see `CopilotPanelController.fit`), so nothing to do here but flip the switch.
    func toggleExpanded() {
        isExpanded.toggle()
    }

    /// The visible close control on the panel. Shuts the Copilot down for this Meeting;
    /// `copilot.md` is still written at Stop from what it collected.
    func closeFromPanel() {
        isRunning = false
        stopLoops()
        panel?.close()
        panel = nil
        if stoppedBecause == nil {
            stoppedBecause = "The Copilot was closed part way through the Meeting."
        }
    }

    /// Called at Stop. Closes the panel and writes `copilot.md`. Cheap and local: nothing
    /// here waits on Claude, so the Summary is never held up.
    @discardableResult
    func stop() -> URL? {
        isRunning = false
        stopLoops()
        panel?.close()
        panel = nil

        guard let folder else { return nil }

        // Whatever is still on the panel counts as not asked.
        var asked: [CopilotSuggestion] = []
        var notAsked: [CopilotSuggestion] = []
        for item in history.reversed() + suggestions {
            if item.isAsked { asked.append(item) } else { notAsked.append(item) }
        }

        guard !asked.isEmpty || !notAsked.isEmpty || stoppedBecause != nil else { return nil }

        let markdown = Copilot.render(asked: asked,
                                      notAsked: notAsked,
                                      stoppedBecause: stoppedBecause,
                                      playbookFound: !playbookIsMissing)
        let url = folder.appendingPathComponent(Copilot.fileName)
        try? markdown.write(to: url, atomically: true, encoding: .utf8)
        self.folder = nil
        return url
    }

    private func stopLoops() {
        loop?.cancel()
        loop = nil
        contextFetch?.cancel()
        contextFetch = nil
        ageTimer?.invalidate()
        ageTimer = nil
    }
}
