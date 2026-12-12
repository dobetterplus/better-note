import Foundation

/// `Notetaker --ingest <audio-file>` — the "road capture" path.
///
/// Chris records a voice memo on his iPhone at a conference; it lands in the Intel Inbox
/// folder on iCloud Drive. This subcommand turns that one file into a normal Meeting
/// folder in the meetings folder — transcript, Claude summary, compressed
/// audio — indistinguishable from a desktop capture except for a "road capture" note.
///
/// Single stream, one speaker ("Chris"), no bleed filter. The Meeting folder's timestamp
/// comes from the audio file's own creation/modification date, not the ingest time.
/// The source file is MOVED out of the inbox (compressed into the folder, or moved
/// as-is), so the same memo can never be processed twice.
enum RoadCapture {

    /// What the ingested audio is saved as inside the Meeting folder.
    static let captureFileName = "capture.m4a"

    static let sourceLabel = "road capture (voice memo)"

    /// Where the iPhone's voice memos land (iCloud Drive).
    static var inboxURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/Intel Inbox",
                                    isDirectory: true)
    }

    static let audioExtensions: Set<String> = ["m4a", "wav"]

    /// Video shot on the road is NOT transcribed — it's routed to the footage folder
    /// project's footage pile for Chris and the editor to work with.
    static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]

    static var footageInboxURL: URL {
        NotetakerSettings.roadFootageFolder
    }

    // MARK: - Inbox sweep (`--ingest-inbox`, run by launchd on folder changes)
    //
    // launchd's WatchPaths fires this; the binary itself does ALL the folder access,
    // because macOS privacy protection (TCC) silently denies `/bin/bash` from launchd
    // any read of ~/Library/Mobile Documents. Notetaker.app has a stable signature, so
    // one Full Disk Access grant (or files prompt) sticks forever.
    //
    // For every audio file: trigger the iCloud download if it's still a placeholder,
    // wait until its size is stable across two checks 5 seconds apart (half-synced
    // files must never reach the transcriber), then ingest it. Ingesting moves the
    // file out of the inbox, so nothing is ever processed twice.

    static func sweepInbox() async -> Int32 {
        // One sweep at a time. launchd does not overlap its own runs, but a sweep started
        // by hand (scripts/intel-inbox-watcher.sh) can land on top of one, and two sweeps
        // on the same memo would make two Meeting folders out of it. The lock is released
        // by the system when this process ends, however it ends.
        guard let lock = SweepLock.acquire() else {
            print("Another inbox sweep is already running; leaving this one to it.")
            return 0
        }
        defer { lock.release() }

        let fm = FileManager.default
        let inbox = inboxURL
        guard fm.fileExists(atPath: inbox.path) else {
            print("Inbox folder missing: \(inbox.path)")
            return 1
        }

        // 1. Placeholders: ask iCloud to materialise them, wait up to 2 minutes.
        startDownloads(in: inbox)
        for _ in 0..<24 where hasPlaceholders(in: inbox) {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            startDownloads(in: inbox)
        }

        // 2. Every fully-synced audio file, oldest first.
        var failures: Int32 = 0
        var handled = 0
        for file in audioFiles(in: inbox) {
            // A file can carry its final name while its bytes are still in the cloud
            // ("dataless") — reading it then fails or, worse, yields a 0-second capture.
            guard isFullyDownloaded(file) else {
                print("Not yet downloaded from iCloud, leaving for the next run: \(file.lastPathComponent)")
                try? fm.startDownloadingUbiquitousItem(at: file)
                continue
            }
            guard await sizeIsStable(file) else {
                print("Still syncing, leaving for the next run: \(file.lastPathComponent)")
                continue
            }
            if videoExtensions.contains(file.pathExtension.lowercased()) {
                if routeVideo(file) {
                    print("Routed to footage folder: \(file.lastPathComponent)")
                } else {
                    print("Couldn't route video, leaving for the next run: \(file.lastPathComponent)")
                    failures += 1
                }
                handled += 1
                continue
            }
            print("Ingesting: \(file.lastPathComponent)")
            let code = await run(audioFile: file)
            if code == 0 {
                print("Done: \(file.lastPathComponent)")
            } else {
                print("Ingest exited \(code) for: \(file.lastPathComponent)")
                failures += 1
            }
            handled += 1
        }
        if handled > 0 { print("Sweep complete: \(handled) file(s) handled.") }
        return failures == 0 ? 0 : 1
    }

    private static func audioFiles(in folder: URL) -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles])) ?? []
        return contents
            .filter {
                let ext = $0.pathExtension.lowercased()
                return audioExtensions.contains(ext) || videoExtensions.contains(ext)
            }
            .sorted { recordedDate(of: $0) < recordedDate(of: $1) }
    }

    // MARK: - Video routing
    //
    // Videos shot on the road go to the footage folder untouched — no transcript,
    // no Meeting folder. A plain-text manifest records what arrived and when.

    /// Move one video into the footage pile and note it in the manifest. True on success.
    private static func routeVideo(_ file: URL) -> Bool {
        let fm = FileManager.default
        let footage = footageInboxURL
        try? fm.createDirectory(at: footage, withIntermediateDirectories: true)

        let recorded = recordedDate(of: file)
        let bytes = ((try? fm.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?
            .int64Value ?? 0

        // Never overwrite footage that's already there — suffix the new arrival instead.
        var destination = footage.appendingPathComponent(file.lastPathComponent)
        var suffix = 2
        while fm.fileExists(atPath: destination.path) {
            let stem = file.deletingPathExtension().lastPathComponent
            destination = footage.appendingPathComponent(
                "\(stem)-\(suffix).\(file.pathExtension)")
            suffix += 1
        }

        guard moveOrCopy(file, to: destination) else { return false }

        appendToManifest(name: destination.lastPathComponent, recorded: recorded, bytes: bytes)
        notify(title: "Footage routed to footage folder: \(destination.lastPathComponent)",
               body: "Saved in footage/_incoming-from-road")
        return true
    }

    /// One line per arrival in `_incoming-from-road/INCOMING.md`.
    private static func appendToManifest(name: String, recorded: Date, bytes: Int64) {
        let manifest = footageInboxURL.appendingPathComponent("INCOMING.md")
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd HH:mm"

        var text = (try? String(contentsOf: manifest, encoding: .utf8)) ?? ""
        if text.isEmpty {
            text = "# Incoming from the road\n\n"
                + "Video dropped into the Intel Inbox while traveling lands here automatically.\n"
                + "One line per file: name · when it was shot · size.\n\n"
        }
        if !text.hasSuffix("\n") { text += "\n" }
        text += "- \(name) · shot \(stamp.string(from: recorded)) · \(AudioCompressor.humanBytes(bytes))\n"
        try? text.write(to: manifest, atomically: true, encoding: .utf8)
    }

    /// `.name.m4a.icloud` placeholder files — not yet downloaded from iCloud.
    private static func hasPlaceholders(in folder: URL) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.contains { $0.hasSuffix(".icloud") }
    }

    /// Ask iCloud to download everything in the folder that isn't local yet.
    private static func startDownloads(in folder: URL) {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasSuffix(".icloud") {
            // ".voicememo.m4a.icloud" stands in for "voicememo.m4a". Anything shorter than
            // that shape (a bare ".icloud") would crash the slicing below.
            guard name.hasPrefix("."), name.count > ".icloud".count + 1 else { continue }
            var real = name
            real.removeFirst()                       // leading dot
            real.removeLast(".icloud".count)
            print("Downloading from iCloud: \(real)")
            try? fm.startDownloadingUbiquitousItem(at: folder.appendingPathComponent(real))
        }
    }

    /// True when the file's bytes are actually on this Mac (not a dataless iCloud stub).
    private static func isFullyDownloaded(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys:
            [.ubiquitousItemDownloadingStatusKey, .isUbiquitousItemKey]) else { return false }
        guard values.isUbiquitousItem == true else { return true }   // plain local file
        return values.ubiquitousItemDownloadingStatus == .current
    }

    /// True once the file's size holds still across two checks 5 seconds apart.
    private static func sizeIsStable(_ url: URL) async -> Bool {
        func size() -> Int64 {
            ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size]
                as? NSNumber)?.int64Value ?? -1
        }
        let first = size()
        guard first > 0 else { return false }
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        let second = size()
        return second == first
    }

    // MARK: - Entry point (called from NotetakerMain)

    static func run(audioFile: URL) async -> Int32 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: audioFile.path) else {
            FileHandle.standardError.write(Data("No such audio file: \(audioFile.path)\n".utf8))
            return 2
        }

        let capturedAt = recordedDate(of: audioFile)
        let originalName = audioFile.lastPathComponent

        let folder: MeetingFolder
        do {
            folder = try MeetingFolder.create(at: capturedAt)
        } catch {
            FileHandle.standardError.write(
                Data("Couldn't create the Meeting folder: \(error.localizedDescription)\n".utf8))
            return 1
        }
        print("Meeting folder: \(folder.url.path)")

        var problems: [String] = []
        var timings: [String: Double] = [:]

        // 1. Transcribe the file where it is (on-device, nothing leaves the Mac).
        print("Transcribing…")
        var segments: [TranscriptSegment] = []
        let transcribeBegan = Date()
        do {
            segments = try await Transcriber.transcribe(fileURL: audioFile, speaker: NotetakerSettings.speakerName)
        } catch {
            problems.append("The voice memo could not be transcribed: \(error.localizedDescription)")
        }
        timings["transcribe_chris"] = Date().timeIntervalSince(transcribeBegan)
        let duration = AudioEnergy.duration(ofFileAt: audioFile)

        // 2. Bring the audio into the Meeting folder — compressed if it isn't AAC already,
        //    moved as-is if it is. Either way it leaves the inbox.
        let finalAudioName = ingestAudio(from: audioFile, into: folder.url, problems: &problems)

        // 3. transcript.md + meeting.json, same writers as a desktop Meeting.
        let markdown = TranscriptWriter.render(segments: segments,
                                               startedAt: capturedAt,
                                               duration: duration,
                                               fileNames: [finalAudioName],
                                               problems: problems)
        try? markdown.write(to: folder.transcriptURL, atomically: true, encoding: .utf8)

        if let data = TranscriptWriter.metadata(startedAt: capturedAt,
                                                duration: duration,
                                                fileNames: [finalAudioName],
                                                engine: Transcriber.engineName,
                                                timings: timings,
                                                problems: problems,
                                                extras: [
                                                    "source": "road-capture",
                                                    "capturedFrom": originalName
                                                ]) {
            try? data.write(to: folder.metadataURL, options: .atomic)
        }
        print("Transcript: \(segments.count) segment(s), \(TranscriptWriter.clock(duration)).")

        // 4. The Claude summary — same Summarizer as the app (subscription login, no API key).
        print("Summarizing…")
        let outcome = await Summarizer.summarize(folder: folder.url)
        var exitCode: Int32 = 0
        switch outcome {
        case .success(let summary, let seconds):
            markSummaryAsRoadCapture(in: folder.url, originalName: originalName)
            print("Summary saved: \(summary.title) (\(String(format: "%.1f", seconds))s)")
        case .skippedEmpty:
            print("No speech found — transcript and audio saved, no summary written.")
        case .failure(let reason):
            // The transcript and audio are safe; the pending file lets the app retry later.
            FileHandle.standardError.write(Data("Summary pending: \(reason)\n".utf8))
            exitCode = 1
        }

        // 5. Tell Chris. osascript, because UserNotifications is unreliable from launchd.
        notify(title: notificationTitle(for: outcome, folder: folder.url))

        return exitCode
    }

    // MARK: - Timestamp

    /// When the memo was actually recorded: the file's creation date, falling back to its
    /// modification date, falling back to now. (iCloud preserves the iPhone's dates.)
    static func recordedDate(of url: URL) -> Date {
        let attributes = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
        if let created = attributes[.creationDate] as? Date { return created }
        if let modified = attributes[.modificationDate] as? Date { return modified }
        return Date()
    }

    // MARK: - Audio

    /// Compress (or move) the source into the Meeting folder and remove it from the inbox.
    /// Returns the file name that is on disk in the folder afterwards.
    private static func ingestAudio(from source: URL,
                                    into folder: URL,
                                    problems: inout [String]) -> String {
        let fm = FileManager.default
        let destination = folder.appendingPathComponent(captureFileName)

        // Voice memos are already AAC `.m4a` — just move them. Anything else (`.wav`…)
        // goes through the same verified compressor the app uses.
        if source.pathExtension.lowercased() == "m4a" {
            if moveOrCopy(source, to: destination) { return captureFileName }
            problems.append("The audio couldn't be moved out of the Intel Inbox.")
            return source.lastPathComponent
        }

        do {
            try syncCompress(source: source, destination: destination)
            try? fm.removeItem(at: source)
            return captureFileName
        } catch {
            problems.append("The audio couldn't be shrunk (\(error.localizedDescription)); "
                + "the original was kept instead.")
            let rawDestination = folder.appendingPathComponent("capture." + source.pathExtension)
            if moveOrCopy(source, to: rawDestination) { return rawDestination.lastPathComponent }
            problems.append("The audio couldn't be moved out of the Intel Inbox either.")
            return source.lastPathComponent
        }
    }

    /// AudioCompressor.compress is async; wrap it so this file reads top-to-bottom.
    private static func syncCompress(source: URL, destination: URL) throws {
        let box = ResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                try await AudioCompressor.compress(source: source, destination: destination)
                box.set(nil)
            } catch {
                box.set(error)
            }
            semaphore.signal()
        }
        semaphore.wait()
        if let error = box.value { throw error }
    }

    /// Move, or (across volumes / odd iCloud states) copy-then-delete. True on success.
    private static func moveOrCopy(_ source: URL, to destination: URL) -> Bool {
        let fm = FileManager.default
        try? fm.removeItem(at: destination)
        if (try? fm.moveItem(at: source, to: destination)) != nil { return true }
        do {
            try fm.copyItem(at: source, to: destination)
            try? fm.removeItem(at: source)
            return true
        } catch {
            return false
        }
    }

    // MARK: - The road-capture note in summary.md

    /// Slip a one-line source note under the summary's title so a road capture is
    /// recognisable at a glance — everything else matches a desktop Meeting exactly.
    private static func markSummaryAsRoadCapture(in folder: URL, originalName: String) {
        let url = folder.appendingPathComponent(Summarizer.summaryFileName)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        var lines = text.components(separatedBy: "\n")
        guard let titleIndex = lines.firstIndex(where: { $0.hasPrefix("# ") }) else { return }
        lines.insert("_Source: \(sourceLabel) — \(originalName)_", at: titleIndex + 1)
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Notification

    private static func notificationTitle(for outcome: SummaryOutcome, folder: URL) -> String {
        switch outcome {
        case .success(let summary, _):
            return "Road capture ready — \(summary.title)"
        case .skippedEmpty:
            return "Road capture saved — no speech found"
        case .failure:
            return "Road capture transcribed — summary pending (\(folder.lastPathComponent))"
        }
    }

    /// `display notification` via osascript — works from launchd, no bundle needed.
    private static var defaultNotifyBody: String {
        let root = NotetakerSettings.meetingsRoot
        return "Filed in \(root.deletingLastPathComponent().lastPathComponent) → \(root.lastPathComponent)"
    }

    private static func notify(title: String, body: String = defaultNotifyBody) {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
        }
        let script = "display notification \"\(escape(body))\" "
            + "with title \"\(escape(title))\""
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var error: Error?
    var value: Error? {
        lock.lock(); defer { lock.unlock() }
        return error
    }
    func set(_ error: Error?) {
        lock.lock(); self.error = error; lock.unlock()
    }
}

/// An exclusive `flock` on a file in Application Support, held for one inbox sweep.
private struct SweepLock {
    let descriptor: Int32

    static func acquire() -> SweepLock? {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Notetaker", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("inbox-sweep.lock").path
        let descriptor = open(path, O_CREAT | O_RDWR, 0o644)
        // Can't make the lock file at all: sweep anyway rather than never again.
        guard descriptor >= 0 else { return SweepLock(descriptor: -1) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return nil
        }
        return SweepLock(descriptor: descriptor)
    }

    func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}
