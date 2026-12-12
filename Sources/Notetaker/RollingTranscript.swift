import Foundation

// =============================================================================
//  RollingTranscript — the live text the Copilot reads. THIS IS THE HOOK.
// =============================================================================
//
//  What it is
//  ----------
//  One of these per Meeting. Both streams pour finished live text into it; it puts them
//  in time order, labels them "Chris" (Mic stream) and "Others" (System stream), throws
//  away the far side leaking into Chris's microphone, and lets anyone ask what has been
//  said lately. Rough live guesses are kept separately for an on-screen "live" line and
//  never join the transcript.
//
//  Nothing in here touches the recording. The files on disk and the after-Stop pass are
//  still the record; this is advice, and it is allowed to be a little wrong.
//
//  The whole interface the Copilot loop (part 2) needs
//  ---------------------------------------------------
//      let mark = await rolling.mark()                     // remember this moment
//      ... 90 seconds later ...
//      if await rolling.wordsAdded(since: mark) >= 40 {     // enough was said to be worth a tick
//          let text = await rolling.recentText(minutes: 6)  // what to send Claude on stdin
//          ...
//      }
//
//  - `mark()` hands back a token for "right now". It is just a running word count, so it
//    is cheap, comparable, and safe to hold for the whole Meeting.
//  - `wordsAdded(since:)` is how a tick is gated: ticket 06 skips a tick when fewer than
//    about 40 new words have landed. Take a fresh `mark()` after every tick you actually
//    run, not after every check.
//  - `recentText(minutes:)` renders the last N minutes as "[MM:SS] Chris: …" lines, oldest
//    first, ready to go on stdin. `fullText()` gives the whole Meeting so far.
//  - `liveLine(for:)` is the rough, not-yet-final guess for one stream. Show it if you
//    want a live feel; never feed it to Claude and never save it.
//
//  Three things part 2 has to know
//  -------------------------------
//  1. **Finished text runs behind the room by about 2.4 seconds** (about 0.8 with fast
//     results on), and Chris's own lines are held a further few seconds while the far side
//     catches up enough to judge bleed. Budget roughly 7 seconds of lag, which is nothing
//     against a 90 second tick.
//  2. **`settle(upTo:)` must be called regularly** (the recorder does it four times a
//     second) or held Mic lines never come out on a call where the far side goes quiet.
//  3. **Live can be switched off mid-Meeting.** If an engine gives up, `isAvailable` goes
//     false and stays false for that Meeting. A Copilot tick should stop rather than
//     quietly work from a transcript that has stopped growing.
//
// =============================================================================

/// A remembered moment in the rolling transcript. Compare two of these to find out how
/// much has been said in between.
struct TranscriptMark: Sendable, Equatable {
    fileprivate let words: Int
    static let start = TranscriptMark(words: 0)
}

actor RollingTranscript {

    /// A Mic line can only be judged once the far side has finished the seconds around it.
    private static let bleedWindow = BleedFilter.window
    /// If the far side stays silent, stop waiting and let the Mic line through anyway.
    private static let maximumHoldSeconds: TimeInterval = 8

    /// Everything settled, in time order. Times are seconds since Record was pressed.
    private var settled: [TranscriptSegment] = []
    /// Mic lines waiting for the far side to catch up so bleed can be judged.
    private var heldMic: [TranscriptSegment] = []
    /// Every System line, kept for judging bleed and for the text itself.
    private var systemLines: [TranscriptSegment] = []
    /// How far the System stream has finished text up to.
    private var systemHorizon: TimeInterval = 0
    /// Running count of words let through, which is all a mark needs to be.
    private var wordCount = 0
    /// The rough live guess per stream, replaced whole every time and cleared on a final.
    private var rough: [String: String] = [:]
    /// Goes false for good if an engine gives up.
    private(set) var isAvailable = true
    /// How many Mic lines were thrown away as the far side leaking into the microphone.
    private(set) var droppedAsBleed = 0

    private let micSpeaker: String
    private let systemSpeaker: String

    init(micSpeaker: String = NotetakerSettings.speakerName, systemSpeaker: String = "Others") {
        self.micSpeaker = micSpeaker
        self.systemSpeaker = systemSpeaker
    }

    // MARK: - Taking text in

    /// Apple's own rule: rough text replaces, finished text appends and clears the rough.
    func apply(_ result: LiveResult) {
        guard isAvailable else { return }

        if let rough = result.roughText {
            self.rough[result.speaker] = rough
            return
        }
        guard !result.finalSegments.isEmpty else { return }
        self.rough[result.speaker] = nil

        for segment in result.finalSegments {
            if segment.speaker == micSpeaker {
                heldMic.append(segment)
            } else {
                insert(segment)
                systemLines.append(segment)
                systemHorizon = max(systemHorizon, segment.end)
            }
        }
        releaseHeldMic(now: max(systemHorizon, heldMic.last?.end ?? 0))
    }

    /// Let go of any Mic lines the far side has now caught up past. The recorder calls
    /// this on its timer so a quiet far side never leaves lines stuck.
    func settle(upTo elapsed: TimeInterval) {
        releaseHeldMic(now: elapsed)
    }

    /// Everything is in; flush whatever is still waiting. Used at Stop and by `--livetest`.
    func finish() {
        releaseHeldMic(now: .greatestFiniteMagnitude)
        rough.removeAll()
    }

    /// An engine gave up. Live text is over for this Meeting.
    func markUnavailable() {
        isAvailable = false
        rough.removeAll()
    }

    // MARK: - Handing text out

    /// A token for "right now", to hand back to `wordsAdded(since:)` later.
    func mark() -> TranscriptMark { TranscriptMark(words: wordCount) }

    /// How many words have been said since that moment. The Copilot's tick gate.
    func wordsAdded(since mark: TranscriptMark) -> Int { max(0, wordCount - mark.words) }

    /// The last N minutes as plain lines, oldest first. What goes to Claude on stdin.
    func recentText(minutes: Double) -> String {
        guard let last = settled.last else { return "" }
        let cutoff = last.end - (minutes * 60)
        return render(settled.filter { $0.end >= cutoff })
    }

    /// The whole Meeting so far, same shape.
    func fullText() -> String { render(settled) }

    /// Everything settled so far, for anyone who wants the pieces rather than the text.
    func segments() -> [TranscriptSegment] { settled }

    /// The rough, still-changing guess for one stream. For an on-screen live line only:
    /// never send it to Claude and never save it.
    func liveLine(for speaker: String) -> String? { rough[speaker] }

    // MARK: - Inside

    /// Keep `settled` in time order. Mic lines arrive late, so this is not always an append.
    private func insert(_ segment: TranscriptSegment) {
        wordCount += segment.text.split(separator: " ").count
        if let last = settled.last, last.start <= segment.start {
            settled.append(segment)
            return
        }
        let position = settled.firstIndex { $0.start > segment.start } ?? settled.endIndex
        settled.insert(segment, at: position)
    }

    /// A held Mic line comes out once the far side has finished the window around it, or
    /// once it has waited long enough that the far side is clearly saying nothing.
    private func releaseHeldMic(now: TimeInterval) {
        guard !heldMic.isEmpty else { return }
        var stillHeld: [TranscriptSegment] = []
        for segment in heldMic {
            let judgeable = systemHorizon >= segment.end + Self.bleedWindow
            let waitedLongEnough = now >= segment.end + Self.bleedWindow + Self.maximumHoldSeconds
            guard judgeable || waitedLongEnough else {
                stillHeld.append(segment)
                continue
            }
            let nearby = systemLines
                .filter { $0.end >= segment.start - Self.bleedWindow && $0.start <= segment.end + Self.bleedWindow }
                .map(\.text)
            if BleedFilter.textRuleFires(micText: segment.text, nearbySystemText: nearby) {
                droppedAsBleed += 1
            } else {
                insert(segment)
            }
        }
        heldMic = stillHeld
    }

    /// One line per turn, the way the finished Transcript reads: runs from the same
    /// speaker are joined so Claude sees a conversation, not a word salad.
    private func render(_ list: [TranscriptSegment]) -> String {
        var lines: [String] = []
        var lastSpeaker: String?
        for segment in list {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if lastSpeaker == segment.speaker, let previous = lines.last {
                lines[lines.count - 1] = previous + " " + text
            } else {
                lines.append("[\(TranscriptWriter.timestamp(segment.start))] \(segment.speaker): \(text)")
                lastSpeaker = segment.speaker
            }
        }
        return lines.joined(separator: "\n")
    }
}
