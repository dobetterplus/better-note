import SwiftUI
import AppKit

/// Entry point. Two headless modes, both of which exit without opening a window:
///   `Notetaker --summarize <Meeting folder>` — re-run just the Summary.
///   `Notetaker --reprocess <Meeting folder>` — re-run transcription, stream alignment,
///     the bleed filter and `transcript.md` / `segments.json`, leaving the Summary alone.
///   `Notetaker --screenlog <Meeting folder>` — describe the kept Frames and (re)write
///     `screen-log.md`, leaving the Transcript and the Summary alone.
///   `Notetaker --copilottest <Meeting folder>` — replay a finished Meeting's Transcript
///     through the Copilot loop at speed and print the Suggestions it would have shown.
///   `Notetaker --compress <Meeting folder>` — shrink an older Meeting's audio to `.m4a`.
///   `Notetaker --ingest <audio file>` — road capture: turn one voice memo into a Meeting folder.
///   `Notetaker --selftest` — a real 20-second Meeting with a simulated audio change.
///   `Notetaker --selftest --snapshot <folder>` — draw the main window to a PNG, off screen,
///     with made-up data (no recording, no Dock icon, nothing read from this Mac).
///   `Notetaker --recover` — finish any Meeting a crash or forced quit left half-done.
///   `Notetaker --livetest <Meeting folder> [--fast]` — replay an already-recorded Meeting
///     through the live text path and write `live-transcript.md` beside `transcript.md`,
///     so the live text and the finished Transcript can be compared on real audio.
@main
enum NotetakerMain {
    static func main() {
        // Headless runs are watched through log files (launchd pipes stdout) — line-buffer
        // them or nothing shows up until exit, and nothing at all if the run is killed.
        setvbuf(stdout, nil, _IOLBF, 0)
        // A child process (Claude Code, ffmpeg) closing its end of a pipe early must come
        // back as a write error, never as a signal that kills the app mid-Meeting.
        signal(SIGPIPE, SIG_IGN)
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--summarize") {
            guard index + 1 < arguments.count else {
                FileHandle.standardError.write(Data("Usage: Notetaker --summarize <Meeting folder>\n".utf8))
                exit(2)
            }
            let folder = URL(fileURLWithPath: arguments[index + 1]).standardizedFileURL
            exit(runSummarizeAndExit(folder: folder))
        }
        if let index = arguments.firstIndex(of: "--reprocess") {
            guard index + 1 < arguments.count else {
                FileHandle.standardError.write(Data("Usage: Notetaker --reprocess <Meeting folder>\n".utf8))
                exit(2)
            }
            let folder = URL(fileURLWithPath: arguments[index + 1]).standardizedFileURL
            exit(runReprocessAndExit(folder: folder))
        }
        if let index = arguments.firstIndex(of: "--screenlog") {
            guard index + 1 < arguments.count else {
                FileHandle.standardError.write(Data("Usage: Notetaker --screenlog <Meeting folder>\n".utf8))
                exit(2)
            }
            let folder = URL(fileURLWithPath: arguments[index + 1]).standardizedFileURL
            exit(runScreenLogAndExit(folder: folder))
        }
        if arguments.contains("--ingest-inbox") {
            exit(runIngestInboxAndExit())
        }
        if let index = arguments.firstIndex(of: "--ingest") {
            guard index + 1 < arguments.count else {
                FileHandle.standardError.write(Data("Usage: Notetaker --ingest <audio file>\n".utf8))
                exit(2)
            }
            let audioFile = URL(fileURLWithPath: arguments[index + 1]).standardizedFileURL
            exit(runIngestAndExit(audioFile: audioFile))
        }
        if let index = arguments.firstIndex(of: "--livetest") {
            guard index + 1 < arguments.count else {
                FileHandle.standardError.write(Data("Usage: Notetaker --livetest <Meeting folder> [--fast]\n".utf8))
                exit(2)
            }
            let folder = URL(fileURLWithPath: arguments[index + 1]).standardizedFileURL
            exit(runLiveTestAndExit(folder: folder, fast: arguments.contains("--fast")))
        }
        if let index = arguments.firstIndex(of: "--copilottest") {
            guard index + 1 < arguments.count else {
                FileHandle.standardError.write(Data("Usage: Notetaker --copilottest <Meeting folder>\n".utf8))
                exit(2)
            }
            let folder = URL(fileURLWithPath: arguments[index + 1]).standardizedFileURL
            exit(runCopilotTestAndExit(folder: folder))
        }
        if let index = arguments.firstIndex(of: "--compress") {
            guard index + 1 < arguments.count else {
                FileHandle.standardError.write(Data("Usage: Notetaker --compress <Meeting folder>\n".utf8))
                exit(2)
            }
            let folder = URL(fileURLWithPath: arguments[index + 1]).standardizedFileURL
            exit(runCompressAndExit(folder: folder))
        }
        if arguments.contains("--recover") {
            // Finish off any Meeting a crash or forced quit left half-done, then exit.
            MainActor.assumeIsolated {
                let recorder = MeetingRecorder()
                Task { @MainActor in
                    let folders = MeetingRecorder.interruptedFolders()
                    print("Interrupted meetings: \(folders.count)")
                    await recorder.recoverInterruptedMeetings()
                    print(recorder.statusText)
                    exit(0)
                }
            }
            RunLoop.main.run()
        }
        if arguments.contains("--selftest"), let index = arguments.firstIndex(of: "--snapshot") {
            guard index + 1 < arguments.count else {
                FileHandle.standardError.write(Data("Usage: Notetaker --selftest --snapshot <folder>\n".utf8))
                exit(2)
            }
            let folder = URL(fileURLWithPath: arguments[index + 1]).standardizedFileURL
            MainActor.assumeIsolated { Snapshot.render(to: folder) }
            exit(0)
        }
        if arguments.contains("--selftest") {
            MainActor.assumeIsolated { runSelfTest() }
            RunLoop.main.run()
        }
        NotetakerApp.main()
    }

    /// `Notetaker --selftest`: a real 20-second Meeting through the real recorder, with
    /// both streams put through a simulated audio-hardware change at 8 seconds. Prints the
    /// Meeting folder and the final status, then exits. Launch it with `open -a` so macOS
    /// credits the microphone and system audio use to Notetaker.
    @MainActor
    private static func runSelfTest() {
        let recorder = MeetingRecorder()
        recorder.withWhom = "Better Note self-test"
        recorder.start()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            print("8s: \(recorder.statusText) · simulating an audio change")
            recorder.simulateAudioChangeForSelfTest()
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            print("12s: notice: \(recorder.audioNotice ?? "none")")
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            print("20s: stopping")
            recorder.stop()
            while !recorder.isBetweenMeetings {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            print("Folder: \(recorder.latestMeetingFolder?.path ?? "none")")
            print("Status: \(recorder.statusText)")
            exit(0)
        }
    }

    /// Replay a finished Meeting's audio through the live text path and write
    /// `live-transcript.md`. Nothing else in the folder is touched.
    private static func runLiveTestAndExit(folder: URL, fast: Bool) -> Int32 {
        guard FileManager.default.fileExists(atPath: folder.path) else {
            FileHandle.standardError.write(Data("No such Meeting folder: \(folder.path)\n".utf8))
            return 2
        }
        let result = DispatchSemaphoreBox()
        Task {
            let outcome = await LiveReplay.run(folder: folder, fastResults: fast) { message in
                print(message)
            }
            for problem in outcome.problems { print(problem) }
            guard let wroteTo = outcome.wroteTo else {
                result.finish(1)
                return
            }
            print("Streams replayed: \(outcome.streams.joined(separator: ", "))")
            print("Dropped buffers: \(outcome.droppedBuffers)"
                  + " · \(NotetakerSettings.speakerName) lines dropped as far-side bleed: \(outcome.droppedAsBleed)")
            print(String(format: "Took %.1fs", outcome.seconds))
            print(wroteTo.path)
            result.finish(outcome.problems.isEmpty ? 0 : 1)
        }
        return result.wait()
    }

    /// Replay an already-recorded Meeting's Transcript through the Copilot loop at speed,
    /// so the Suggestions can be seen without sitting through a call.
    private static func runCopilotTestAndExit(folder: URL) -> Int32 {
        guard FileManager.default.fileExists(atPath: folder.path) else {
            FileHandle.standardError.write(Data("No such Meeting folder: \(folder.path)\n".utf8))
            return 2
        }
        let result = DispatchSemaphoreBox()
        Task {
            result.finish(await CopilotReplay.run(folder: folder) { print($0) })
        }
        return result.wait()
    }

    /// Shrink an older Meeting folder's audio by hand. Same checks as the app: the raw
    /// file is only removed once the small one has been proved good.
    private static func runCompressAndExit(folder: URL) -> Int32 {
        guard FileManager.default.fileExists(atPath: folder.path) else {
            FileHandle.standardError.write(Data("No such Meeting folder: \(folder.path)\n".utf8))
            return 2
        }
        let result = DispatchSemaphoreBox()
        Task {
            let outcome = await AudioCompressor.run(folder: folder) { message in print(message) }
            guard !outcome.streams.isEmpty else {
                print("No audio in \(folder.lastPathComponent).")
                result.finish(0)
                return
            }
            for stream in outcome.streams {
                if stream.didCompress {
                    print("\(stream.finalName): \(AudioCompressor.humanBytes(stream.rawBytes))"
                          + " → \(AudioCompressor.humanBytes(stream.finalBytes))")
                } else if let problem = stream.problem {
                    print("\(stream.finalName): kept as-is — \(problem)")
                } else {
                    print("\(stream.finalName): already compressed"
                          + " (\(AudioCompressor.humanBytes(stream.finalBytes)))")
                }
            }
            if outcome.rawBytes > 0 {
                print("Total: \(AudioCompressor.humanBytes(outcome.rawBytes))"
                      + " → \(AudioCompressor.humanBytes(outcome.compressedBytes))")
            }
            result.finish(outcome.problems.isEmpty ? 0 : 1)
        }
        return result.wait()
    }

    /// Describe the Frames in an existing Meeting folder and rewrite `screen-log.md`.
    /// Frames that already have a line are left alone, so this can be run again after a
    /// Claude usage limit and it picks up where it stopped.
    private static func runScreenLogAndExit(folder: URL) -> Int32 {
        guard FileManager.default.fileExists(atPath: folder.path) else {
            FileHandle.standardError.write(Data("No such Meeting folder: \(folder.path)\n".utf8))
            return 2
        }
        let result = DispatchSemaphoreBox()
        Task {
            let outcome = await ScreenLogger.describeIfNeeded(folder: folder) { message in
                print(message)
            }
            switch outcome {
            case .noFrames:
                print("No frames in \(folder.lastPathComponent) — the screen wasn't captured.")
                result.finish(0)
            case .alreadyDone(let described):
                print("All \(described) screens are already described.")
                print(folder.appendingPathComponent(MeetingFolder.screenLogFileName).path)
                result.finish(0)
            case .described(let count, let total, let seconds):
                print("Described \(count) of \(total) screens in \(String(format: "%.1f", seconds))s.")
                print(folder.appendingPathComponent(MeetingFolder.screenLogFileName).path)
                result.finish(0)
            case .failure(let described, let remaining, let reason):
                print("Described \(described) screens, \(remaining) left.")
                FileHandle.standardError.write(Data("Screen log stopped: \(reason)\n".utf8))
                result.finish(1)
            }
        }
        return result.wait()
    }

    /// Re-run everything up to (but not including) the Summary on an existing Meeting folder.
    private static func runReprocessAndExit(folder: URL) -> Int32 {
        guard FileManager.default.fileExists(atPath: folder.path) else {
            FileHandle.standardError.write(Data("No such Meeting folder: \(folder.path)\n".utf8))
            return 2
        }
        let result = DispatchSemaphoreBox()
        Task {
            let outcome = await MeetingProcessor.reprocess(folder: folder) { message in
                print(message)
            }
            print("Kept \(outcome.segments.count) of \(outcome.decisions.count) segments "
                  + "(dropped \(outcome.droppedText) as repeated text, \(outcome.droppedEnergy) as too quiet).")
            for problem in outcome.problems { print("Note: \(problem)") }
            print(folder.appendingPathComponent(MeetingFolder.transcriptFileName).path)
            print(folder.appendingPathComponent(MeetingFolder.segmentsFileName).path)
            result.finish(0)
        }
        return result.wait()
    }

    /// Sweep the Intel Inbox for new voice memos (see RoadCapture.swift). NOTE: this must
    /// stay a plain helper function — a `Task {}` written inline in `main()` inherits the
    /// entry point's MainActor isolation, and blocking the main thread on the semaphore
    /// then deadlocks it before it ever runs.
    private static func runIngestInboxAndExit() -> Int32 {
        let result = DispatchSemaphoreBox()
        Task {
            result.finish(await RoadCapture.sweepInbox())
        }
        return result.wait()
    }

    /// One-shot "road capture" ingest of a voice-memo audio file (see RoadCapture.swift).
    private static func runIngestAndExit(audioFile: URL) -> Int32 {
        let result = DispatchSemaphoreBox()
        Task {
            result.finish(await RoadCapture.run(audioFile: audioFile))
        }
        return result.wait()
    }

    private static func runSummarizeAndExit(folder: URL) -> Int32 {
        let result = DispatchSemaphoreBox()
        Task {
            let outcome = await Summarizer.summarize(folder: folder)
            switch outcome {
            case .success(let summary, let seconds):
                print("Summary saved: \(summary.title) (\(String(format: "%.1f", seconds))s)")
                print(folder.appendingPathComponent(Summarizer.summaryFileName).path)
                result.finish(0)
            case .skippedEmpty:
                print("No speech in the transcript — nothing to summarize.")
                result.finish(0)
            case .failure(let reason):
                FileHandle.standardError.write(Data("Summary failed: \(reason)\n".utf8))
                result.finish(1)
            }
        }
        return result.wait()
    }
}

private final class DispatchSemaphoreBox: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private var code: Int32 = 1
    func finish(_ value: Int32) {
        code = value
        semaphore.signal()
    }
    func wait() -> Int32 {
        semaphore.wait()
        return code
    }
}

struct NotetakerApp: App {
    @NSApplicationDelegateAdaptor(NotetakerAppDelegate.self) private var appDelegate

    init() {
        Theme.registerFonts()
        MeetingNotifier.shared.install()
    }

    var body: some Scene {
        Window("Better Note", id: "notetaker-main") {
            ContentView()
                .environmentObject(appDelegate.recorder)
                .frame(minWidth: 420, minHeight: 540)
                .task { appDelegate.recorder.retryPendingSummariesOnLaunch() }
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
    }
}

/// Owns the recorder so a quit (Cmd-Q, the menu, closing the window, logging out) can
/// ask before it throws a Meeting away.
@MainActor
final class NotetakerAppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    let recorder = MeetingRecorder()

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch recorder.quitSituation {
        case .free:
            return .terminateNow

        case .recording:
            let alert = NSAlert()
            alert.messageText = "A meeting is recording"
            alert.informativeText = "Stop and Quit saves the audio (and the video, if one is being "
                + "made) so nothing is lost. The transcript and summary are written the next time "
                + "you open Better Note."
            alert.addButton(withTitle: "Keep Recording")
            alert.addButton(withTitle: "Stop and Quit")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
            Task { @MainActor in
                await recorder.stopForQuit()
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater

        case .writingUp:
            let alert = NSAlert()
            alert.messageText = "Better Note is still writing up the last meeting"
            alert.informativeText = "If you quit now, it picks up where it left off the next time "
                + "you open Better Note. Nothing recorded is lost."
            alert.addButton(withTitle: "Keep Going")
            alert.addButton(withTitle: "Quit Anyway")
            return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var recorder: MeetingRecorder
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 0) {
            header

            VStack(spacing: 16) {
                Button(action: recorder.toggle) {
                    HStack(spacing: 8) {
                        if recorder.isRecording {
                            Circle().fill(Color.white).frame(width: 8, height: 8)
                        } else {
                            PlusMark(size: 12)
                        }
                        Text(recorder.isRecording ? "Stop" : "Record")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(BrandButtonStyle(
                    fill: recorder.isRecording ? Theme.stop : nil,
                    label: .white
                ))
                .disabled(recorder.isBusy)
                .opacity(recorder.isBusy ? 0.5 : 1)

                Text(TranscriptWriter.clock(recorder.elapsed))
                    .font(Theme.font(34, .light))
                    .monospacedDigit()
                    .foregroundStyle(recorder.isRecording ? Theme.ink : Theme.inkSoft)

                VStack(alignment: .leading, spacing: 10) {
                    SectionLabel(text: "LEVELS")
                    LevelMeter(label: "Mic", level: recorder.micLevel)
                    LevelMeter(label: "Their side", level: recorder.systemLevel)
                    if recorder.isRecording {
                        Text(recorder.liveTextStatus)
                            .font(Theme.font(11))
                            .foregroundStyle(Theme.inkSoft)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let notice = recorder.audioNotice {
                            Text(notice)
                                .font(Theme.font(11))
                                .foregroundStyle(Theme.ink)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .card()

                VStack(alignment: .leading, spacing: 10) {
                    SectionLabel(text: "OPTIONS")
                    ScreenOptions()
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .card()

                VStack(alignment: .leading, spacing: 8) {
                    SectionLabel(text: "STATUS")
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        if recorder.isBusy {
                            ProgressView().controlSize(.small).tint(Theme.accent)
                        }
                        Text(recorder.statusText)
                            .font(Theme.font(12))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                    }

                    if let label = recorder.lastMeetingLabel {
                        Text("Last meeting: \(label)")
                            .font(Theme.font(11))
                            .foregroundStyle(Theme.inkSoft)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    HStack(spacing: 10) {
                        Button("Open Meeting folder") {
                            recorder.revealMeetingFolder()
                        }
                        .disabled(recorder.latestMeetingFolder == nil)

                        if recorder.latestSummaryURL != nil, !recorder.isRecording {
                            Button("Open Summary") {
                                recorder.openSummary()
                            }
                        }

                        if recorder.summaryIsPending, !recorder.isRecording {
                            Button("Retry summary") {
                                recorder.retrySummary()
                            }
                            .disabled(recorder.isBusy)
                        }
                    }
                    .buttonStyle(QuietButtonStyle())
                    .padding(.top, 2)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .card()

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 20)
        }
        // Width is fixed; height grows with what is showing, so the bottom row is never cut off.
        .frame(width: 420)
        .frame(minHeight: 540, alignment: .top)
        .background(Theme.canvas)
        .contentShape(Rectangle())
        .onTapGesture {
            // Clicking the window background drops the keyboard out of the text box.
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
    }

    /// The blue header band: gold "+" and the app name centered (clear of the window buttons on
    /// the left), the real DoBetter logo in light colors at the right.
    private var header: some View {
        ZStack {
            Theme.rail(dark: scheme == .dark, horizontal: true)
            HStack(spacing: 7) {
                PlusMark(size: 13)
                Text("Better Note")
                    .font(Theme.font(16, .semibold))
                    .foregroundStyle(Color(hex: 0xF1F7FF))
            }
            HStack {
                if Theme.drawFakeLights {
                    HStack(spacing: 8) {
                        ForEach([0xFF5F57, 0xFEBC2E, 0x28C840], id: \.self) { c in
                            Circle().fill(Color(hex: UInt32(c))).frame(width: 12, height: 12)
                        }
                    }
                }
                Spacer()
                DoBetterLogo(onDarkGround: true)
                    .scaleEffect(0.8, anchor: .trailing)
            }
            .padding(.horizontal, 16)
        }
        .frame(height: 52)
    }
}

/// The two switches, the "Who is this with?" box, and everything the screen side has to
/// say. All of it is optional: audio records whatever happens here.
struct ScreenOptions: View {
    @EnvironmentObject private var recorder: MeetingRecorder
    /// Which control the keyboard is in. `nil` means the text box is not being edited.
    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case withWhom }

    private var captureScreenBinding: Binding<Bool> {
        Binding(get: { recorder.captureScreen }, set: { recorder.setCaptureScreen($0) })
    }

    private var saveVideoBinding: Binding<Bool> {
        Binding(get: { recorder.saveVideo }, set: { recorder.setSaveVideo($0) })
    }

    private var copilotBinding: Binding<Bool> {
        Binding(get: { recorder.copilotOn }, set: { recorder.setCopilot($0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Capture their screen", isOn: captureScreenBinding)
                .disabled(recorder.isRecording || recorder.isBusy)

            Toggle("Also save a video", isOn: saveVideoBinding)
                .disabled(!recorder.captureScreen || recorder.isRecording || recorder.isBusy)
                .padding(.leading, 25)

            Toggle("Copilot", isOn: copilotBinding)
                .disabled(!recorder.copilotIsAvailable || recorder.isRecording || recorder.isBusy)
                .help(recorder.copilotIsAvailable
                      ? "Shows private suggestions in a small floating note during the call."
                      : "The Copilot needs Claude Code on this Mac.")

            TextField("Who is this with? (optional)", text: $recorder.withWhom)
                .textFieldStyle(BrandTextFieldStyle())
                .focused($focusedField, equals: .withWhom)
                .onSubmit { focusedField = nil }
                .disabled(recorder.isRecording || recorder.isBusy)
                .padding(.top, 2)

            if recorder.isCapturingScreen, let source = recorder.screenSourceName {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Theme.stop)
                        .frame(width: 7, height: 7)
                    Text("Capturing screen: \(source)")
                        .font(Theme.font(11))
                        .foregroundStyle(Theme.inkSoft)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            } else if !recorder.isRecording, let source = recorder.screenSourceName {
                Text("Ready to capture: \(source)")
                    .font(Theme.font(11))
                    .foregroundStyle(Theme.inkSoft)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let message = recorder.screenMessage {
                Text(message)
                    .font(Theme.font(11))
                    .foregroundStyle(Theme.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                if recorder.screenNeedsPermission {
                    Button("Open System Settings") { recorder.openScreenSettings() }
                }
                if recorder.canPickScreenAgain {
                    Button("Pick the window again") { recorder.pickScreenAgain() }
                }
            }
            .buttonStyle(QuietButtonStyle())
        }
        .toggleStyle(BrandToggleStyle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            // A click on anything that is not a control ends editing, the way a normal
            // text box behaves: the typed name is already in the recorder.
            focusedField = nil
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
    }
}

/// A live level bar, so a silent (permission-denied) stream is obvious within a second or two.
struct LevelMeter: View {
    let label: String
    let level: Float

    var body: some View {
        HStack(spacing: 12) {
            Text(label)
                .font(Theme.font(11, .medium))
                .foregroundStyle(Theme.inkSoft)
                .frame(width: 70, alignment: .leading)

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(Theme.tint)
                    Rectangle()
                        .fill(level > 0.9 ? AnyShapeStyle(Theme.stop)
                                          : AnyShapeStyle(LinearGradient(colors: [Theme.navy, Theme.lightBlue],
                                                                         startPoint: .leading, endPoint: .trailing)))
                        .frame(width: max(0, min(1, CGFloat(level))) * geometry.size.width)
                        .animation(.linear(duration: 0.08), value: level)
                }
            }
            .frame(height: 6)
            .clipShape(RoundedRectangle(cornerRadius: 2))
        }
    }
}
