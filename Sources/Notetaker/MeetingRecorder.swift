import Foundation
import AVFoundation
import AppKit
import Combine
import ScreenCaptureKit

/// Drives one Meeting: start both streams, stop both, transcribe, write the Transcript.
@MainActor
final class MeetingRecorder: ObservableObject {

    enum Phase: Equatable {
        case idle
        /// Record was pressed and the streams are warming up. Further presses are ignored.
        case starting
        case recording
        case transcribing
        case summarizing
        case compressing
        case done
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var statusText: String = "Idle"
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var micLevel: Float = 0
    @Published private(set) var systemLevel: Float = 0
    @Published private(set) var latestMeetingFolder: URL?
    @Published private(set) var lastMeetingLabel: String?
    @Published private(set) var summaryIsPending: Bool = false
    /// A plain-English note about the audio hardware changing mid-Meeting, shown while
    /// recording ("Mic reconnected after an audio change at 10:42").
    @Published private(set) var audioNotice: String?

    // MARK: - Screen capture (feature A)

    /// "Capture their screen" — watches one window or screen for the Frames and the
    /// Screen log. Off every launch and off again after every Meeting, on purpose:
    /// flipping it is the consent habit.
    @Published private(set) var captureScreen: Bool = false
    /// "Also save a video" — writes `video.mp4` as well. Only usable with the first switch on.
    @Published private(set) var saveVideo: Bool = false
    /// The optional "Who is this with?" box. Names the Meeting folder.
    @Published var withWhom: String = ""
    /// What the picker handed back, shown as "Capturing screen: …".
    @Published private(set) var screenSourceName: String?
    /// True only while pictures are actually being taken.
    @Published private(set) var isCapturingScreen: Bool = false
    /// A plain-English line about the screen, shown under the switches. Never about audio.
    @Published private(set) var screenMessage: String?
    /// Whether that message should come with an "Open System Settings" button.
    @Published private(set) var screenNeedsPermission: Bool = false
    /// Whether the "Pick the window again" button should be offered.
    @Published private(set) var canPickScreenAgain: Bool = false

    /// The stream itself, and what it was told to watch.
    private var screenCapture: ScreenCapture?
    /// Decides which pictures are worth keeping as Frames. Lives for the whole Meeting, so a
    /// restarted capture carries on from the same history and the same cap.
    private var frameSampler: FrameSampler?
    /// How many Frames this Meeting kept, remembered after the sampler is let go.
    private var meetingFramesKept = 0
    /// How many screens ended up described, for the "meeting ready" notification.
    private var screensDescribed = 0
    private var screenFilter: SCContentFilter?
    /// Bumped when a capture is restarted mid-Meeting, so a second Video does not
    /// overwrite the first one.
    private var videoSegment = 1
    /// What was in the "Who is this with?" box when Record was pressed.
    private var meetingWithWhom: String?
    /// What the Meeting actually watched, kept for `meeting.json` after the switches reset.
    private var meetingScreenSource: String?
    private var meetingVideoSaved = false

    var isRecording: Bool { phase == .recording }
    /// Nothing recording, starting, or being written up.
    var isBetweenMeetings: Bool {
        switch phase {
        case .idle, .done, .failed: return true
        default: return false
        }
    }
    var isBusy: Bool {
        phase == .starting || phase == .transcribing || phase == .summarizing || phase == .compressing
    }

    private let micRecorder = MicStreamRecorder()
    private let systemRecorder = SystemStreamRecorder()

    // MARK: - Live text (feature C part 1)

    /// The rolling transcript the Copilot loop reads while the Meeting is still going.
    /// Advisory only: the files on disk and the after-Stop pass are still the record.
    private(set) var rollingTranscript = RollingTranscript()
    private var liveMic: LiveTranscriber?
    private var liveSystem: LiveTranscriber?
    private var liveMicOffsetApplied = false
    private var liveSystemOffsetApplied = false

    /// True once at least one stream is producing live text.
    @Published private(set) var liveTextIsOn = false
    /// True if live text gave up during this Meeting. It never comes back until the next one.
    @Published private(set) var liveTextIsUnavailable = false

    // MARK: - Copilot (feature C part 2)

    /// The "Copilot" switch. Off every launch and off again after every Meeting, the same
    /// consent habit as the two screen switches.
    @Published private(set) var copilotOn: Bool = false
    /// False when Claude Code is not on this Mac, which greys the switch out.
    @Published private(set) var copilotIsAvailable: Bool = false
    /// The live helper itself. The floating panel watches this directly.
    let copilot = CopilotSession()

    /// The one line the window shows about live text while recording.
    var liveTextStatus: String {
        liveTextIsUnavailable ? "Live text: unavailable" : "Live text: on"
    }

    private var meetingFolder: MeetingFolder?
    private var startedAt: Date?
    /// The moment Record was pressed — the zero point both streams get aligned to.
    private var recordPressedAt: Date?
    private var timer: Timer?
    private var problems: [String] = []
    /// Audio reconnects during this Meeting. Kept in `meeting.json` only, so they never
    /// show up in the Transcript or the Summary.
    private var audioEvents: [String] = []
    private var transcriptHasNotes = false
    /// Keeps the Mac from idle-sleeping (and App Nap from throttling us) from Record until
    /// the Meeting is fully written up.
    private var awakeActivity: NSObjectProtocol?
    /// Finishing the Video after Stop. The write-up and a quit both wait on it.
    private var screenStopTask: Task<Void, Never>?
    private var micOffsetSaved = false
    private var systemOffsetSaved = false

    init(snapshotDemo: Bool = false) {
        // The off-screen snapshot never goes looking for anything on this Mac.
        if snapshotDemo { return }
        // Looking for the Claude launcher can end in a login shell, so keep it off the
        // main thread. Until it answers, the Copilot switch stays greyed out.
        Task.detached(priority: .utility) {
            let found = Summarizer.locateClaude() != nil
            await MainActor.run { [weak self] in self?.copilotIsAvailable = found }
        }
    }

    /// `--selftest --snapshot` only: made-up values so the window can be drawn off screen.
    /// Nothing here is read from this Mac, and nothing is recorded.
    func loadSnapshotDemo(summaryFolder: URL) {
        statusText = "Done. Summary saved."
        lastMeetingLabel = "Acme Dental \u{2013} intro call"
        withWhom = "Acme Dental"
        copilotIsAvailable = true
        latestMeetingFolder = summaryFolder
        micLevel = 0.62
        systemLevel = 0.38
    }

    // MARK: - Record

    /// The "Copilot" switch on the Start sheet.
    func setCopilot(_ on: Bool) {
        guard !isRecording, !isBusy else { return }
        copilotOn = on && copilotIsAvailable
    }

    func toggle() {
        switch phase {
        case .recording: stop()
        case .starting, .transcribing, .summarizing, .compressing: break
        default: start()
        }
    }

    func start() {
        // Claimed right here, before anything is awaited, so a double-click can never
        // start a second Meeting into a second folder.
        switch phase {
        case .idle, .done, .failed: break
        default: return
        }
        phase = .starting
        statusText = "Starting…"
        summaryIsPending = false
        audioNotice = nil
        holdAwake()
        Task { await startRecording() }
    }

    private func startRecording() async {
        meetingFolder = nil
        problems = []
        audioEvents = []
        micLevel = 0
        systemLevel = 0
        meetingScreenSource = nil
        meetingVideoSaved = false
        meetingFramesKept = 0
        screensDescribed = 0

        // Ask for the microphone up front so the prompt appears before we try to record.
        let micGranted = await AVCaptureDevice.requestAccess(for: .audio)

        let typedName = MeetingFolder.safeNamePart(withWhom)
        meetingWithWhom = typedName

        let folder: MeetingFolder
        do {
            folder = try MeetingFolder.create(withWhom: typedName)
        } catch {
            fail("Couldn't create the Meeting folder: \(error.localizedDescription)")
            return
        }
        meetingFolder = folder
        latestMeetingFolder = folder.url

        // Everything downstream is measured from this instant.
        let pressedAt = Date()
        recordPressedAt = pressedAt

        // A `meeting.json` from the first second, marked "recording", so a crash or a
        // forced quit leaves a folder the next launch knows to finish off.
        micOffsetSaved = false
        systemOffsetSaved = false
        var opening: [String: Any] = [
            "startedAt": ISO8601DateFormatter().string(from: pressedAt),
            "status": "recording",
            "files": [MeetingFolder.micFileName, MeetingFolder.systemFileName]
        ]
        if let typedName, !typedName.isEmpty { opening["withWhom"] = typedName }
        MeetingMetadata.patch(at: folder.metadataURL, with: opening)

        // System stream first — its Core Audio setup is the slow one, so starting it
        // ahead of the Mic stream keeps both first-buffer offsets small.
        systemRecorder.onLevel = { [weak self] level in
            Task { @MainActor in self?.systemLevel = level }
        }
        systemRecorder.onRestart = { [weak self] error in
            MainActor.assumeIsolated { self?.audioStreamRestarted(.system, error: error) }
        }
        do {
            try systemRecorder.start(writingTo: folder.systemFileURL)
            // Wait (briefly) until the System stream is actually delivering audio before the
            // Mic stream starts, so the mic never records seconds the system side can't
            // vouch for — that's what lets the bleed filter stay conservative.
            // The tap only delivers once something is playing, so never wait long — the mic
            // must be rolling within a second of Record even on a silent call.
            statusText = "Starting…"
            let deadline = Date().addingTimeInterval(1.0)
            while systemRecorder.firstBufferDate == nil, Date() < deadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        } catch {
            problems.append("System stream didn't start: \(error.localizedDescription)")
        }

        // Mic stream
        if micGranted {
            micRecorder.onLevel = { [weak self] level in
                Task { @MainActor in self?.micLevel = level }
            }
            // An audio hardware change used to end the whole Meeting. Now the Mic stream
            // reconnects on its own and the window says so.
            micRecorder.onRestart = { [weak self] error in
                MainActor.assumeIsolated { self?.audioStreamRestarted(.mic, error: error) }
            }
            do {
                try micRecorder.start(writingTo: folder.micFileURL)
            } catch {
                problems.append("Mic stream didn't start: \(error.localizedDescription)")
            }
        } else {
            problems.append("Microphone access was denied, so the Mic stream is empty.")
        }

        guard micRecorder.isRecording || systemRecorder.isRecording else {
            fail("Neither stream could start. " + problems.joined(separator: " "))
            return
        }

        startedAt = pressedAt
        elapsed = 0
        phase = .recording
        statusText = "Recording…"

        // The clock starts before the screen is touched, so the timer never sits at 0:00
        // while audio is already rolling and screen capture is still warming up.
        let ticker = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let startedAt = self.startedAt, self.isRecording else { return }
                self.elapsed = Date().timeIntervalSince(startedAt)
                self.applyLiveClockOffsets()
                self.saveStreamOffsetsOnce()
                // Chris's lines wait a few seconds for the far side to catch up before
                // they can be judged. Without this nudge they would stick on a quiet call.
                if self.liveTextIsOn {
                    await self.rollingTranscript.settle(upTo: self.elapsed)
                }
            }
        }
        RunLoop.main.add(ticker, forMode: .common)
        timer = ticker

        // Live text listens in on the buffers already going to disk. Nothing below this
        // line can stop the Meeting being recorded.
        startLiveText()

        // The Copilot, if Chris asked for one. It reads the rolling transcript, it never
        // touches the recording, and its panel is excluded from every screen share.
        if copilotOn && !liveTextIsUnavailable {
            let rolling = rollingTranscript
            copilot.start(folder: folder.url,
                          withWhom: meetingWithWhom,
                          rolling: rolling,
                          liveTextIsAvailable: { [weak self] in
                              guard let self else { return false }
                              return self.liveTextIsOn && !self.liveTextIsUnavailable
                          },
                          nextTo: mainWindow())
        }

        // Audio is safely rolling before the screen is touched. Nothing below this line
        // can stop the Meeting being recorded.
        videoSegment = 1
        if captureScreen, let filter = screenFilter {
            await startScreenCapture(filter: filter, folder: folder)
        }
    }

    // MARK: - Stop

    func stop() {
        guard phase == .recording else { return }

        timer?.invalidate()
        timer = nil
        audioNotice = nil

        // The Video is finished off before the audio work starts, so the file is complete
        // by the time Chris opens the Meeting folder.
        let sampler = frameSampler
        let capture = screenCapture
        stopScreenCapture(finishInBackground: false)
        screenStopTask = Task {
            await capture?.stop()
            await sampler?.drain()
        }

        stopLiveText()

        // Closes the panel and writes `copilot.md`. Local and instant: the Summary is next
        // in line and is never held up by it.
        copilot.stop()
        copilotOn = false

        micRecorder.stop()
        systemRecorder.stop()
        micLevel = 0
        systemLevel = 0

        guard let folder = meetingFolder, let startedAt else {
            phase = .idle
            statusText = "Idle"
            return
        }

        let duration = Date().timeIntervalSince(startedAt)
        elapsed = duration
        phase = .transcribing
        statusText = "Transcribing…"

        Task { await finish(folder: folder, startedAt: startedAt, duration: duration) }
    }

    private func finish(folder: MeetingFolder, startedAt: Date, duration: TimeInterval) async {
        defer { letSleep() }

        // The Video and the last Frames are complete before anything reads them.
        await screenStopTask?.value
        screenStopTask = nil

        // How long after the Record press each stream actually started delivering audio.
        // The two engines warm up at different speeds, so without this their timestamps
        // sit on different clocks and the merged Transcript comes out in the wrong order.
        var localProblems = problems
        var micOffset: TimeInterval = 0
        var systemOffset: TimeInterval = 0

        if let first = micRecorder.firstBufferDate {
            micOffset = max(0, first.timeIntervalSince(startedAt))
        } else if FileManager.default.fileExists(atPath: folder.micFileURL.path) {
            localProblems.append("The Mic stream never reported when its audio began, so its timings start at zero.")
        }

        if let first = systemRecorder.firstBufferDate {
            systemOffset = max(0, first.timeIntervalSince(startedAt))
        } else if FileManager.default.fileExists(atPath: folder.systemFileURL.path) {
            localProblems.append("The System stream never reported when its audio began, so its timings start at zero.")
        }

        let outcome = await MeetingProcessor.process(
            folder: folder.url,
            startedAt: startedAt,
            duration: duration,
            micStartOffset: micOffset,
            systemStartOffset: systemOffset,
            problems: localProblems,
            progress: { [weak self] message in
                Task { @MainActor in self?.statusText = message }
            }
        )

        if let json = TranscriptWriter.metadata(
            startedAt: startedAt,
            duration: duration,
            fileNames: outcome.fileNames,
            engine: Transcriber.engineName,
            timings: outcome.timings,
            problems: outcome.problems,
            extras: MeetingProcessor.metadataExtras(micStartOffset: micOffset,
                                                    systemStartOffset: systemOffset,
                                                    outcome: outcome)
                .merging(["systemSilenceFilledFrames": systemRecorder.silenceFilledFrames,
                          "micReconnects": micRecorder.restartCount,
                          "systemReconnects": systemRecorder.restartCount,
                          "audioEvents": audioEvents,
                          "status": "processing"]) { _, new in new }
                .merging(screenMetadataExtras()) { _, new in new }
        ) {
            try? json.write(to: folder.metadataURL, options: .atomic)
        }

        problems = []

        // The Transcript is safe on disk from here on — summarizing can only add to it.
        transcriptHasNotes = !outcome.problems.isEmpty
        await runSummary(folder: folder.url, transcriptHadSpeech: !outcome.segments.isEmpty)

        // Last, so the "meeting ready" notification isn't held up by the encoding.
        await compressAudio(folder: folder.url)
        MeetingMetadata.patch(at: folder.metadataURL, with: ["status": "finished"])
    }

    // MARK: - Shrinking the audio

    /// Re-encode both streams to small `.m4a` files once the Transcript and the Summary
    /// are safely written, and point the written files at the new names.
    private func compressAudio(folder: URL) async {
        let statusBefore = statusText
        let phaseBefore = phase
        phase = .compressing
        statusText = "Compressing audio…"

        let outcome = await AudioCompressor.run(folder: folder)

        phase = phaseBefore
        if outcome.problems.isEmpty {
            statusText = statusBefore
        } else {
            statusText = statusBefore + " (audio kept full size)"
        }
    }

    // MARK: - Summary

    /// Ask Claude for the Summary, then tell Chris — by notification and in the window.
    private func runSummary(folder: URL, transcriptHadSpeech: Bool) async {
        lastMeetingLabel = folder.lastPathComponent

        // The Screen log first, so the Summary can be given it. It does nothing at all when
        // there was no Screen capture, and a problem here never stops the Summary.
        phase = .summarizing
        await runScreenLog(folder: folder)

        guard transcriptHadSpeech else {
            phase = .done
            summaryIsPending = false
            statusText = "Done — transcript empty"
            return
        }

        phase = .summarizing
        statusText = "Summarizing…"

        let outcome = await Summarizer.summarize(folder: folder)

        phase = .done
        switch outcome {
        case .success:
            summaryIsPending = false
            let title = MeetingMetadata.title(forFolder: folder)
            lastMeetingLabel = title
            statusText = transcriptHasNotes
                ? "Done — transcript and summary saved (transcript has notes)"
                : "Done — transcript and summary saved"
            await MeetingNotifier.shared.notify(
                title: "Meeting ready",
                body: "\(title) — transcript and summary saved" + screensDescribedNote,
                folder: folder
            )
        case .skippedEmpty:
            summaryIsPending = false
            statusText = "Done — transcript empty"
        case .failure(let reason):
            summaryIsPending = true
            statusText = "Done — transcript saved, " + Summarizer.plainReason(reason)
            await MeetingNotifier.shared.notify(
                title: "Transcript ready",
                body: "\(folder.lastPathComponent) — summary pending" + screensDescribedNote,
                folder: folder
            )
        }
    }

    /// Describe the kept Frames and write `screen-log.md`. Silent when there are no Frames.
    private func runScreenLog(folder: URL) async {
        let outcome = await ScreenLogger.describeIfNeeded(folder: folder) { [weak self] message in
            Task { @MainActor in self?.statusText = message }
        }
        switch outcome {
        case .noFrames:
            screensDescribed = 0
        case .alreadyDone(let described):
            screensDescribed = described
        case .described(_, let total, _):
            screensDescribed = total
        case .failure(let described, _, let reason):
            screensDescribed = described
            statusText = ScreenLogger.plainReason(reason)
        }
    }

    /// "14 screens described", or nothing at all when the screen was never captured.
    private var screensDescribedNote: String {
        guard screensDescribed > 0 else { return "" }
        return ", \(screensDescribed) screen\(screensDescribed == 1 ? "" : "s") described"
    }

    /// The "Retry summary" button.
    func retrySummary() {
        // Only between Meetings: a retry during a recording used to take over the phase,
        // and Stop then did nothing.
        switch phase {
        case .idle, .done, .failed: break
        default: return
        }
        guard let folder = latestMeetingFolder else { return }
        Task { await runSummary(folder: folder, transcriptHadSpeech: true) }
    }

    /// True when the newest Meeting has a `summary.md` to open.
    var latestSummaryURL: URL? {
        guard let folder = latestMeetingFolder else { return nil }
        let url = folder.appendingPathComponent(Summarizer.summaryFileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The "Open Summary" button.
    func openSummary() {
        guard let url = latestSummaryURL else { return }
        NSWorkspace.shared.open(url)
    }

    /// On launch, quietly work through any Meeting whose Summary never landed — one at a time.
    func retryPendingSummariesOnLaunch() {
        Task {
            // First, any Meeting a crash or a forced quit left half-done.
            await recoverInterruptedMeetings()

            let waiting = Summarizer.pendingFolders()
            let folders = (waiting + ScreenLogger.pendingFolders().filter { pending in
                !waiting.contains(pending)
            }).sorted { $0.lastPathComponent < $1.lastPathComponent }
            guard !folders.isEmpty else {
                if latestMeetingFolder == nil, let newest = newestMeetingFolder() {
                    latestMeetingFolder = newest
                    lastMeetingLabel = MeetingMetadata.title(forFolder: newest)
                }
                return
            }

            for (index, folder) in folders.enumerated() {
                guard phase == .idle || phase == .done else { return }
                statusText = "Catching up (\(index + 1) of \(folders.count))…"
                await runScreenLog(folder: folder)
                let outcome = await Summarizer.summarize(folder: folder)
                // Chris may have pressed Record while Claude was working. Leave the window
                // alone then: it belongs to the new Meeting.
                guard phase == .idle || phase == .done else { return }
                latestMeetingFolder = folder
                switch outcome {
                case .success:
                    lastMeetingLabel = MeetingMetadata.title(forFolder: folder)
                    summaryIsPending = false
                    statusText = "Summary saved for \(folder.lastPathComponent)"
                case .skippedEmpty:
                    summaryIsPending = false
                    statusText = "Nothing to summarize in \(folder.lastPathComponent)"
                case .failure(let reason):
                    lastMeetingLabel = folder.lastPathComponent
                    summaryIsPending = true
                    statusText = Summarizer.plainReason(reason).prefix(1).uppercased()
                        + Summarizer.plainReason(reason).dropFirst()
                }
            }
        }
    }

    // MARK: - Crash recovery

    /// Meetings whose `meeting.json` still says "recording" or "processing": the app was
    /// quit, crashed, or the Mac lost power before the write-up finished. The raw audio
    /// survives all of those, so transcribe it, summarize it and shrink it now.
    /// Only folders written by this version carry the marker, so old Meetings are never
    /// touched.
    func recoverInterruptedMeetings() async {
        let folders = Self.interruptedFolders()
        guard !folders.isEmpty else { return }
        holdAwake()
        defer { letSleep() }

        for (index, folder) in folders.enumerated() {
            guard isBetweenMeetings else { return }
            let label = "Finishing an interrupted meeting (\(index + 1) of \(folders.count))"
            statusText = label + "…"
            let metadataURL = folder.appendingPathComponent(MeetingFolder.metadataFileName)
            MeetingMetadata.patch(at: metadataURL, with: ["recovered": true])
            MeetingMetadata.appendProblem(
                "Better Note closed before this Meeting was written up; it was finished on the next launch.",
                at: metadataURL)

            let transcriptURL = folder.appendingPathComponent(MeetingFolder.transcriptFileName)
            if !FileManager.default.fileExists(atPath: transcriptURL.path) {
                _ = await MeetingProcessor.reprocess(folder: folder) { [weak self] message in
                    Task { @MainActor in
                        guard let self, self.isBetweenMeetings
                        else { return }
                        self.statusText = label + ": " + message
                    }
                }
            }
            guard isBetweenMeetings else { return }

            let summaryURL = folder.appendingPathComponent(Summarizer.summaryFileName)
            let pendingURL = folder.appendingPathComponent(Summarizer.pendingFileName)
            if !FileManager.default.fileExists(atPath: summaryURL.path),
               !FileManager.default.fileExists(atPath: pendingURL.path) {
                await runScreenLog(folder: folder)
                _ = await Summarizer.summarize(folder: folder)
            }
            guard isBetweenMeetings else { return }

            _ = await AudioCompressor.run(folder: folder)
            MeetingMetadata.patch(at: metadataURL, with: ["status": "finished"])

            latestMeetingFolder = folder
            lastMeetingLabel = MeetingMetadata.title(forFolder: folder)
            statusText = "Finished an interrupted meeting: \(folder.lastPathComponent)"
            await MeetingNotifier.shared.notify(
                title: "Interrupted meeting recovered",
                body: "\(MeetingMetadata.title(forFolder: folder)): transcript saved",
                folder: folder
            )
        }
    }

    nonisolated static func interruptedFolders() -> [URL] {
        let root = NotetakerSettings.meetingsRoot
        let children = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return children
            .filter { $0.hasDirectoryPath }
            .filter { folder in
                let url = folder.appendingPathComponent(MeetingFolder.metadataFileName)
                guard let data = try? Data(contentsOf: url),
                      let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let status = payload["status"] as? String else { return false }
                return status == "recording" || status == "processing"
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: - Staying awake

    private func holdAwake() {
        guard awakeActivity == nil else { return }
        awakeActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Recording and writing up a meeting")
    }

    private func letSleep() {
        guard let activity = awakeActivity, phase != .recording, phase != .starting else { return }
        ProcessInfo.processInfo.endActivity(activity)
        awakeActivity = nil
    }

    // MARK: - Quitting

    /// What a quit has to deal with right now.
    enum QuitSituation { case free, recording, writingUp }

    var quitSituation: QuitSituation {
        switch phase {
        case .recording, .starting: return .recording
        case .transcribing, .summarizing, .compressing: return .writingUp
        default: return .free
        }
    }

    /// "Stop and Quit": close both audio files and finish the Video so everything on disk
    /// is playable. The write-up is picked up on the next launch.
    func stopForQuit() async {
        if phase == .starting {
            // Let the start finish so there is something to stop.
            for _ in 0..<40 where phase == .starting {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        stop()
        await screenStopTask?.value
    }

    // MARK: - Audio hardware changing mid-Meeting

    /// `--selftest` only: put both streams through a reconnect, as an AirPods switch would.
    func simulateAudioChangeForSelfTest() {
        micRecorder.simulateHardwareChangeForSelfTest()
        systemRecorder.simulateOutputChangeForSelfTest()
    }

    private enum AudioStream {
        case mic, system
        var shown: String { self == .mic ? "Mic" : "Their side" }
        var recorded: String { self == .mic ? "Mic stream" : "System stream" }
    }

    private func audioStreamRestarted(_ stream: AudioStream, error: Error?) {
        guard isRecording else { return }
        let when = ScreenLog.wallClock()
        if let error {
            audioNotice = "\(stream.shown) audio dropped after an audio change at \(when). Trying again…"
            audioEvents.append("\(when): the \(stream.recorded) could not reconnect after an audio change: "
                               + error.localizedDescription)
        } else {
            audioNotice = "\(stream.shown) audio reconnected after an audio change at \(when)."
            audioEvents.append("\(when): the audio hardware changed; the \(stream.recorded) reconnected "
                               + "and the gap was filled with silence.")
        }
        if let folder = meetingFolder {
            MeetingMetadata.patch(at: folder.metadataURL, with: ["audioEvents": audioEvents])
        }
    }

    /// Put each stream's start offset into `meeting.json` as soon as it is known, so an
    /// interrupted Meeting can still be lined up when it is recovered.
    private func saveStreamOffsetsOnce() {
        guard let folder = meetingFolder, let startedAt else { return }
        var extras: [String: Any] = [:]
        if !micOffsetSaved, let first = micRecorder.firstBufferDate {
            extras["micStartOffsetSeconds"] = (max(0, first.timeIntervalSince(startedAt)) * 100).rounded() / 100
            micOffsetSaved = true
        }
        if !systemOffsetSaved, let first = systemRecorder.firstBufferDate {
            extras["systemStartOffsetSeconds"] = (max(0, first.timeIntervalSince(startedAt)) * 100).rounded() / 100
            systemOffsetSaved = true
        }
        if !extras.isEmpty { MeetingMetadata.patch(at: folder.metadataURL, with: extras) }
    }

    private func newestMeetingFolder() -> URL? {
        let root = NotetakerSettings.meetingsRoot
        let children = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return children
            .filter { $0.hasDirectoryPath }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .last
    }

    // MARK: - Live text

    /// Start listening in on both streams. Additive by design: if any of it fails, the
    /// recording, the Transcript, the Summary and the Screen log carry on untouched.
    private func startLiveText() {
        rollingTranscript = RollingTranscript()
        liveTextIsOn = false
        liveTextIsUnavailable = false
        liveMicOffsetApplied = false
        liveSystemOffsetApplied = false

        let rolling = rollingTranscript
        let deliver: @Sendable (LiveResult) -> Void = { result in
            Task { await rolling.apply(result) }
        }
        let report: @Sendable (String) -> Void = { [weak self] message in
            NSLog("Notetaker: %@", message)
            Task { @MainActor in self?.liveTextGaveUp() }
        }

        var starters: [(LiveTranscriber, AVAudioFormat)] = []

        if micRecorder.isRecording, let format = micRecorder.streamFormat {
            let live = LiveTranscriber(speaker: NotetakerSettings.speakerName, fastResults: true,
                                       onResult: deliver, onProblem: report)
            liveMic = live
            micRecorder.onAudioBuffer = { [weak live] buffer in live?.feed(buffer) }
            starters.append((live, format))
        }
        if systemRecorder.isRecording, let format = systemRecorder.streamFormat {
            let live = LiveTranscriber(speaker: "Others", fastResults: true,
                                       onResult: deliver, onProblem: report)
            liveSystem = live
            systemRecorder.onAudioBuffer = { [weak live] buffer in live?.feed(buffer) }
            starters.append((live, format))
        }

        guard !starters.isEmpty else { return }

        Task { [weak self] in
            for (live, format) in starters {
                do {
                    try await live.start(sourceFormat: format)
                    await MainActor.run {
                        guard let self, !self.liveTextIsUnavailable else { return }
                        self.liveTextIsOn = true
                        self.applyLiveClockOffsets()
                    }
                } catch {
                    NSLog("Notetaker: live text for the %@ stream could not start: %@",
                          live.speaker, error.localizedDescription)
                    await MainActor.run { self?.liveTextGaveUp() }
                    return
                }
            }
        }
    }

    /// Put both streams on the same clock, the same way the after-Stop pass does: each
    /// stream's first buffer of audio lands a little after Record was pressed.
    private func applyLiveClockOffsets() {
        guard let startedAt else { return }
        if !liveMicOffsetApplied, let first = micRecorder.firstBufferDate {
            liveMic?.setClockOffset(max(0, first.timeIntervalSince(startedAt)))
            liveMicOffsetApplied = true
        }
        if !liveSystemOffsetApplied, let first = systemRecorder.firstBufferDate {
            liveSystem?.setClockOffset(max(0, first.timeIntervalSince(startedAt)))
            liveSystemOffsetApplied = true
        }
    }

    /// One engine giving up ends live text for the rest of this Meeting. Everything that
    /// matters keeps running.
    private func liveTextGaveUp() {
        guard !liveTextIsUnavailable else { return }
        liveTextIsUnavailable = true
        liveTextIsOn = false
        micRecorder.onAudioBuffer = nil
        systemRecorder.onAudioBuffer = nil
        let mic = liveMic
        let system = liveSystem
        let rolling = rollingTranscript
        liveMic = nil
        liveSystem = nil
        Task.detached {
            await rolling.markUnavailable()
            await mic?.stop()
            await system?.stop()
        }
    }

    /// Stop listening in. Runs off to the side so Stop never waits on it.
    private func stopLiveText() {
        micRecorder.onAudioBuffer = nil
        systemRecorder.onAudioBuffer = nil
        let mic = liveMic
        let system = liveSystem
        let rolling = rollingTranscript
        liveMic = nil
        liveSystem = nil
        liveTextIsOn = false
        guard mic != nil || system != nil else { return }
        Task.detached {
            await mic?.stop()
            await system?.stop()
            await rolling.finish()
        }
    }

    // MARK: - Screen capture

    /// The "Capture their screen" switch. Turning it on asks macOS for permission if it
    /// has not been given, then puts up Apple's own picker so Chris can choose the window
    /// the meeting is in, or a whole screen. Cancelling the picker turns the switch back off.
    func setCaptureScreen(_ on: Bool) {
        guard !isRecording, !isBusy else { return }
        guard on else {
            captureScreen = false
            saveVideo = false
            screenFilter = nil
            screenSourceName = nil
            screenMessage = nil
            screenNeedsPermission = false
            return
        }

        screenMessage = nil
        screenNeedsPermission = false

        guard ScreenCapture.hasPermission || ScreenCapture.requestPermission() else {
            captureScreen = false
            saveVideo = false
            screenFilter = nil
            screenSourceName = nil
            screenNeedsPermission = true
            screenMessage = "Better Note needs permission to see the screen. Audio records "
                + "either way. Once you allow it, quit Better Note and open it again."
            return
        }

        captureScreen = true
        ScreenPicker.shared.present { [weak self] choice in
            guard let self else { return }
            switch choice {
            case .picked(let filter):
                self.screenFilter = filter
                self.screenSourceName = ScreenCapture.sourceName(for: filter)
                self.screenMessage = nil
            case .cancelled:
                self.captureScreen = false
                self.saveVideo = false
                self.screenFilter = nil
                self.screenSourceName = nil
            case .failed(let reason):
                self.captureScreen = false
                self.saveVideo = false
                self.screenFilter = nil
                self.screenSourceName = nil
                self.screenMessage = "Couldn't show the window picker: " + reason
            }
        }
    }

    /// The "Also save a video" switch. Only reachable while the first switch is on.
    func setSaveVideo(_ on: Bool) {
        guard !isRecording, !isBusy else { return }
        saveVideo = on && captureScreen
    }

    /// Opens Privacy & Security, Screen & System Audio Recording.
    func openScreenSettings() {
        ScreenCapture.openScreenRecordingSettings()
    }

    private func startScreenCapture(filter: SCContentFilter, folder: MeetingFolder) async {
        let capture = ScreenCapture()
        capture.onStopped = { [weak self] error in
            Task { @MainActor in self?.screenCaptureStoppedOnItsOwn(error) }
        }
        // The Frame sampler gets a still picture roughly every ten seconds and decides which
        // ones are worth keeping. It does its work on its own queue, so nothing here waits.
        let sampler = frameSampler ?? FrameSampler(folder: folder.url,
                                                   startedAt: startedAt ?? Date())
        frameSampler = sampler
        capture.onFrame = { image, takenAt in
            sampler.consider(image, at: takenAt)
        }

        let videoURL = saveVideo ? videoFileURL(in: folder) : nil
        do {
            try await capture.start(filter: filter, videoURL: videoURL)
            screenCapture = capture
            isCapturingScreen = true
            meetingScreenSource = screenSourceName
            meetingVideoSaved = saveVideo
            screenMessage = nil
            canPickScreenAgain = false
        } catch {
            screenCapture = nil
            isCapturingScreen = false
            if isPermissionRefusal(error) {
                screenNeedsPermission = true
                screenMessage = "Better Note needs permission to see the screen. "
                    + "Audio is still recording."
            } else {
                screenMessage = "Couldn't start watching the screen. Audio is still recording."
            }
            problems.append("Screen capture didn't start: \(error.localizedDescription)")
        }
    }

    /// True when macOS refused because Screen Recording is off for Notetaker.
    private func isPermissionRefusal(_ error: Error) -> Bool {
        let problem = error as NSError
        guard problem.domain == SCStreamErrorDomain else { return false }
        return problem.code == SCStreamError.Code.userDeclined.rawValue
    }

    /// `video.mp4` the first time, `video-2.mp4` and so on if the capture had to be
    /// restarted part way through the Meeting.
    private func videoFileURL(in folder: MeetingFolder) -> URL {
        guard videoSegment > 1 else { return folder.videoURL }
        return folder.url.appendingPathComponent("video-\(videoSegment).mp4")
    }

    /// The watched window was closed, or macOS stopped the capture. The Meeting keeps
    /// recording; only the screen side is affected.
    private func screenCaptureStoppedOnItsOwn(_ error: Error) {
        guard isRecording, isCapturingScreen else { return }
        isCapturingScreen = false
        canPickScreenAgain = true
        screenMessage = "Screen capture stopped. Audio is still recording."
        if let folder = meetingFolder {
            ScreenLog.append(
                "Screen capture stopped at \(ScreenLog.wallClock()); audio kept going.",
                to: folder.url
            )
        }
        problems.append("Screen capture stopped part way through: \(error.localizedDescription)")
    }

    /// The "Pick the window again" button. Points the same capture at a new window when it
    /// is still alive, and starts a fresh one when it is not.
    func pickScreenAgain() {
        guard isRecording, let folder = meetingFolder else { return }
        let liveCapture = screenCapture
        ScreenPicker.shared.present { [weak self] choice in
            guard let self else { return }
            switch choice {
            case .cancelled:
                break
            case .failed(let reason):
                self.screenMessage = "Couldn't show the window picker: " + reason
            case .picked(let filter):
                self.screenFilter = filter
                self.screenSourceName = ScreenCapture.sourceName(for: filter)
                Task { await self.resumeScreenCapture(filter: filter,
                                                      folder: folder,
                                                      existing: liveCapture) }
            }
        }
    }

    private func resumeScreenCapture(filter: SCContentFilter,
                                     folder: MeetingFolder,
                                     existing: ScreenCapture?) async {
        if let existing, existing.isRunning {
            do {
                try await existing.updateFilter(filter)
                isCapturingScreen = true
                canPickScreenAgain = false
                screenMessage = nil
                meetingScreenSource = screenSourceName
                return
            } catch {
                // Fall through and start a fresh one.
            }
        }
        await existing?.stop()
        screenCapture = nil
        // A finished Video file can't be reopened, so the next stretch gets its own file.
        if meetingVideoSaved { videoSegment += 1 }
        await startScreenCapture(filter: filter, folder: folder)
        if isCapturingScreen, let folder = meetingFolder {
            ScreenLog.append(
                "Screen capture picked up again at \(ScreenLog.wallClock()) on "
                    + (screenSourceName ?? "the screen") + ".",
                to: folder.url
            )
        }
    }

    /// Stop watching the screen and finish the Video, then put both switches back to off
    /// so the next Meeting starts from nothing.
    private func stopScreenCapture(finishInBackground: Bool = true) {
        if let sampler = frameSampler {
            meetingFramesKept = sampler.framesKept
            frameSampler = nil
        }
        let capture = screenCapture
        screenCapture = nil
        isCapturingScreen = false
        canPickScreenAgain = false
        if finishInBackground, let capture {
            Task { await capture.stop() }
        }
        captureScreen = false
        saveVideo = false
        screenFilter = nil
        screenSourceName = nil
        screenMessage = nil
        withWhom = ""
    }

    /// The screen-side keys `meeting.json` carries.
    private func screenMetadataExtras() -> [String: Any] {
        var extras: [String: Any] = [:]
        if let name = meetingWithWhom, !name.isEmpty { extras["withWhom"] = name }
        extras["screenCaptured"] = meetingScreenSource != nil
        if let source = meetingScreenSource { extras["screenSource"] = source }
        extras["videoSaved"] = meetingVideoSaved
        // Read again now that the sampler has drained: the last Frame may have landed late.
        extras["framesKept"] = Self.countFrames(in: meetingFolder?.framesURL) ?? meetingFramesKept
        return extras
    }

    // MARK: - Helpers

    private static func countFrames(in folder: URL?) -> Int? {
        guard let folder,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        return names.filter { $0.lowercased().hasSuffix(".jpg") }.count
    }

    /// The Notetaker window, so the panel can be put beside it rather than over it.
    private func mainWindow() -> NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue == "notetaker-main" }
            ?? NSApp.mainWindow
            ?? NSApp.windows.first { $0.isVisible }
    }

    func revealMeetingFolder() {
        guard let url = latestMeetingFolder else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func fail(_ message: String) {
        phase = .failed(message)
        statusText = message
        timer?.invalidate()
        timer = nil
        micRecorder.stop()
        systemRecorder.stop()
        copilot.stop()
        copilotOn = false
        stopScreenCapture()
        if let folder = meetingFolder {
            MeetingMetadata.patch(at: folder.metadataURL, with: ["status": "failed"])
        }
        letSleep()
    }
}
