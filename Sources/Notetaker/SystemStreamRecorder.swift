import Foundation
import AVFoundation
import AudioToolbox
import CoreAudio

/// Records the **System stream** — everyone else's side of the Meeting, as it plays
/// out of the Mac — using a Core Audio process tap.
///
/// Recipe (Apple "Capturing system audio with Core Audio taps" + insidegui/AudioCap):
///   CATapDescription(stereoGlobalTapButExcludeProcesses:)
///     -> AudioHardwareCreateProcessTap
///     -> private aggregate device carrying the tap in its tap list
///     -> AudioDeviceCreateIOProcIDWithBlock -> AudioDeviceStart
///     -> AVAudioFile.write, in the tap's own format (kAudioTapPropertyFormat).
///
/// This needs `NSAudioCaptureUsageDescription` in Info.plist. macOS prompts the first
/// time we start the aggregate device. If the person denies it we get pure silence and
/// there is no API to ask — hence the level meter in the UI.
///
/// The file lives for the whole Meeting, but the tap and its device do not have to: when
/// the Mac's output changes (AirPods connect, a monitor wakes, Zoom changes the sample
/// rate) the tap is rebuilt on the new output and carries on writing into the same file.
/// The seconds it took are filled with silence so the file stays on real time.
final class SystemStreamRecorder {

    /// Every bit of state the IOProc touches lives on this queue.
    private let queue = DispatchQueue(label: "com.chriscordon.notetaker.systemstream", qos: .userInitiated)

    // Device side (main thread only). Rebuilt on every restart.
    private var tapID = AudioObjectID.unknownObject
    private var aggregateDeviceID = AudioObjectID.unknownObject
    private var outputDeviceID = AudioObjectID.unknownObject
    private var ioProcID: AudioDeviceIOProcID?
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var sampleRateListener: AudioObjectPropertyListenerBlock?
    private var restartWork: DispatchWorkItem?
    private var restartAttempts = 0

    // File side (queue only once recording). Lives for the whole Meeting.
    private var file: AVAudioFile?
    /// What the file is written in. Fixed at Start.
    private var fileFormat: AVAudioFormat?
    /// What the current device hands us. Changes only on a restart.
    private var deviceFormat: AVAudioFormat?
    /// Only when the device's format no longer matches the file's.
    private var converter: AVAudioConverter?
    /// Device-clock sample position we expect the next buffer to start at.
    private var expectedSampleTime: Double?
    /// Host-clock second the last written buffer ended at, for gaps across a restart.
    private var lastEndHostSeconds: Double?
    private var fillGapAfterRestart = false
    private let meter = LevelThrottle()

    /// Frames of silence inserted to keep the file on real time (diagnostic).
    var silenceFilledFrames: Int64 { queue.sync { storedSilenceFilledFrames } }
    private var storedSilenceFilledFrames: Int64 = 0

    private(set) var isRecording = false
    /// How many times the tap had to be rebuilt during this Meeting.
    private(set) var restartCount = 0

    /// The wall-clock moment the very first buffer of audio actually arrived, taken from
    /// the IOProc's own timestamp. `nil` means this stream never delivered any audio.
    var firstBufferDate: Date? { firstBufferLock.withLock { storedFirstBufferDate } }
    /// The same moment as a mach host time, for anyone who wants the raw reading.
    var firstBufferHostTime: UInt64? { firstBufferLock.withLock { storedFirstBufferHostTime } }

    private let firstBufferLock = NSLock()
    private var storedFirstBufferDate: Date?
    private var storedFirstBufferHostTime: UInt64?

    // The two callbacks are set from the main thread and read on the tap's queue, so
    // both sit behind a lock.
    private let callbackLock = NSLock()
    private var storedOnLevel: ((Float) -> Void)?
    private var storedOnAudioBuffer: ((AVAudioPCMBuffer) -> Void)?

    /// Called on an audio thread with a 0...1 level, about 15 times a second. Keep it cheap.
    var onLevel: ((Float) -> Void)? {
        get { callbackLock.withLock { storedOnLevel } }
        set { callbackLock.withLock { storedOnLevel = newValue } }
    }
    /// Called on the tap's queue with the same buffer that just went to the file, so live
    /// text can listen in without a second tap. The buffer may point at the tap's own
    /// memory and is only good inside this call, so anything here must finish with it now.
    var onAudioBuffer: ((AVAudioPCMBuffer) -> Void)? {
        get { callbackLock.withLock { storedOnAudioBuffer } }
        set { callbackLock.withLock { storedOnAudioBuffer = newValue } }
    }

    /// Called on the main thread after the tap had to be rebuilt mid-Meeting. `nil` means
    /// it came back; an error means it could not (it keeps trying a few more times).
    var onRestart: ((Error?) -> Void)?

    /// The format this stream is actually recording at — the aggregate device's true rate,
    /// which is not always the rate the tap reports. Live text must build its converter
    /// from this one, or the audio gets stretched about 9% and every timing drifts.
    /// It never changes during a Meeting, even across a restart.
    var streamFormat: AVAudioFormat? { fileFormat }

    // MARK: - Start

    func start(writingTo url: URL) throws {
        guard !isRecording else { return }

        firstBufferLock.withLock {
            storedFirstBufferDate = nil
            storedFirstBufferHostTime = nil
        }

        let built: (format: AVAudioFormat, streamDescription: AudioStreamBasicDescription)
        do {
            built = try buildDevice()
        } catch {
            tearDownDevice()
            throw error
        }

        // Write in the tap's own format, PCM, no conversion.
        let settings: [String: Any] = [
            AVFormatIDKey: built.streamDescription.mFormatID,
            AVSampleRateKey: built.format.sampleRate,
            AVNumberOfChannelsKey: built.format.channelCount
        ]
        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: built.format.isInterleaved
            )
        } catch {
            tearDownDevice()
            throw error
        }

        fileFormat = built.format
        queue.sync {
            file = audioFile
            deviceFormat = built.format
            converter = nil
            expectedSampleTime = nil
            lastEndHostSeconds = nil
            fillGapAfterRestart = false
            storedSilenceFilledFrames = 0
        }
        restartCount = 0
        restartAttempts = 0

        do {
            try startIO()
        } catch {
            tearDownDevice()
            queue.sync { file = nil }
            fileFormat = nil
            throw error
        }

        isRecording = true
        listenForDefaultOutputChanges()
    }

    /// The tap, and the private aggregate device it hangs off, on whatever the Mac is
    /// playing through right now. Leaves the IDs set so `tearDownDevice` can undo a
    /// half-built device.
    private func buildDevice() throws -> (format: AVAudioFormat, streamDescription: AudioStreamBasicDescription) {
        // Exclude our own audio so the app never records itself.
        var excluded: [AudioObjectID] = []
        if let ownProcess = try? AudioObjectID.processObject(forPID: getpid()) {
            excluded = [ownProcess]
        }

        let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        tapDescription.uuid = UUID()
        tapDescription.muteBehavior = .unmuted   // keep the meeting audible in the room

        var newTapID = AudioObjectID.unknownObject
        var err = AudioHardwareCreateProcessTap(tapDescription, &newTapID)
        guard err == noErr, newTapID.isValidObject else {
            throw CoreAudioError("Could not create the system audio tap (\(err))")
        }
        tapID = newTapID

        // Read the tap's format — never assume a sample rate.
        var streamDescription = try tapID.tapStreamDescription()
        guard let tapFormat = AVAudioFormat(streamDescription: &streamDescription) else {
            throw CoreAudioError("The system audio tap reported a format we can't read.")
        }

        // The aggregate device the tap hangs off. Private = it never shows up in Sound settings.
        let output = try AudioObjectID.defaultOutputDevice()
        let outputUID = try output.deviceUID()
        outputDeviceID = output

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Better Note System Stream",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapDescription.uuid.uuidString
                ]
            ]
        ]

        var newAggregateID = AudioObjectID.unknownObject
        err = AudioHardwareCreateAggregateDevice(description as CFDictionary, &newAggregateID)
        guard err == noErr, newAggregateID.isValidObject else {
            throw CoreAudioError("Could not create the audio device for the System stream (\(err))")
        }
        aggregateDeviceID = newAggregateID

        // The tap *reports* a sample rate, but the aggregate device actually runs at the
        // output device's clock (Chris's speakers: 44.1 kHz vs the tap's reported 48 kHz).
        // Writing 44.1 kHz frames into a 48 kHz-labelled file made every recording play ~9%
        // fast, so later words landed seconds early. Trust the device's real rate.
        var format = tapFormat
        if let deviceRate = try? aggregateDeviceID.readValue(kAudioDevicePropertyNominalSampleRate,
                                                             defaultValue: Double(0)),
           deviceRate > 0, abs(deviceRate - tapFormat.sampleRate) > 1,
           let corrected = AVAudioFormat(commonFormat: tapFormat.commonFormat,
                                         sampleRate: deviceRate,
                                         channels: tapFormat.channelCount,
                                         interleaved: tapFormat.isInterleaved) {
            NSLog("Notetaker: system tap reported %.0f Hz but device runs at %.0f Hz, using device rate",
                  tapFormat.sampleRate, deviceRate)
            format = corrected
        }
        return (format, streamDescription)
    }

    /// Attach the IOProc and start the device. The file must already be open.
    private func startIO() throws {
        var newIOProcID: AudioDeviceIOProcID?
        var err = AudioDeviceCreateIOProcIDWithBlock(&newIOProcID, aggregateDeviceID, queue) {
            [weak self] _, inInputData, inInputTime, _, _ in
            self?.handleInput(inInputData, at: inInputTime)
        }
        guard err == noErr, let newIOProcID else {
            throw CoreAudioError("Could not attach to the System stream device (\(err))")
        }
        ioProcID = newIOProcID

        // This is the call that triggers the "System Audio Recording" prompt the first time.
        err = AudioDeviceStart(aggregateDeviceID, ioProcID)
        guard err == noErr else {
            throw CoreAudioError("Could not start recording the System stream (\(err))")
        }
        listenForSampleRateChanges()
    }

    // MARK: - Audio arriving (tap queue)

    private func handleInput(_ inInputData: UnsafePointer<AudioBufferList>,
                             at inInputTime: UnsafePointer<AudioTimeStamp>) {
        guard let currentFile = file, let currentFormat = deviceFormat, let target = fileFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: currentFormat,
                                            bufferListNoCopy: inInputData,
                                            deallocator: nil) else { return }

        noteFirstBuffer(inInputTime)

        let stamp = inInputTime.pointee
        let hostSeconds = (stamp.mFlags.contains(.hostTimeValid) && stamp.mHostTime > 0)
            ? HostClock.seconds(stamp.mHostTime)
            : HostClock.seconds(mach_absolute_time())

        // The tap was rebuilt: fill the seconds it was away so the file stays on real time.
        if fillGapAfterRestart {
            fillGapAfterRestart = false
            if let lastEnd = lastEndHostSeconds {
                let gap = hostSeconds - lastEnd
                if gap > 0.01, gap < 3600 { writeSilence(seconds: gap, into: currentFile, format: target) }
            }
        }

        // Keep the file on real time. When nothing is playing, the tap can deliver fewer
        // buffers than real time and the file's timeline silently shrinks. Each buffer is
        // stamped with its position on the device clock — fill any gap with exact silence.
        if stamp.mFlags.contains(.sampleTimeValid) {
            if let expected = expectedSampleTime {
                let gap = stamp.mSampleTime - expected
                if gap > 1, gap < 3600 * currentFormat.sampleRate {
                    writeSilence(seconds: gap / currentFormat.sampleRate, into: currentFile, format: target)
                }
            }
            expectedSampleTime = stamp.mSampleTime + Double(buffer.frameLength)
        }

        if let level = meter.next(AudioLevel.peak(of: buffer)) { onLevel?(level) }

        let toWrite: AVAudioPCMBuffer?
        if let converter {
            toWrite = StreamConversion.convert(buffer, with: converter, to: target)
        } else {
            toWrite = buffer
        }
        if let toWrite {
            try? currentFile.write(from: toWrite)
            onAudioBuffer?(toWrite)
        }
        lastEndHostSeconds = hostSeconds + Double(buffer.frameLength) / currentFormat.sampleRate
    }

    private func writeSilence(seconds: Double, into file: AVAudioFile, format: AVAudioFormat) {
        var toFill = AVAudioFrameCount((seconds * format.sampleRate).rounded())
        storedSilenceFilledFrames += Int64(toFill)
        while toFill > 0 {
            let chunk = min(toFill, 48_000)
            if let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) {
                silence.frameLength = chunk   // zero-initialised
                try? file.write(from: silence)
            }
            toFill -= chunk
        }
    }

    /// Stamp the moment the first buffer arrived — this is what the two streams get aligned on.
    private func noteFirstBuffer(_ timeStamp: UnsafePointer<AudioTimeStamp>) {
        firstBufferLock.lock()
        defer { firstBufferLock.unlock() }
        guard storedFirstBufferDate == nil else { return }
        let stamp = timeStamp.pointee
        let hostTime = (stamp.mFlags.contains(.hostTimeValid) && stamp.mHostTime > 0)
            ? stamp.mHostTime
            : mach_absolute_time()
        storedFirstBufferHostTime = hostTime
        storedFirstBufferDate = HostClock.date(forHostTime: hostTime)
    }

    // MARK: - The output changing underneath us

    private func listenForDefaultOutputChanges() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.isRecording else { return }
            let now = (try? AudioObjectID.defaultOutputDevice()) ?? AudioObjectID.unknownObject
            if now != self.outputDeviceID { self.scheduleRestart() }
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID.systemObject, &address, .main, block) == noErr {
            defaultOutputListener = block
        }
    }

    private func listenForSampleRateChanges() {
        guard aggregateDeviceID.isValidObject else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let device = aggregateDeviceID
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.isRecording, device == self.aggregateDeviceID else { return }
            let rate = (try? device.readValue(kAudioDevicePropertyNominalSampleRate,
                                              defaultValue: Double(0))) ?? 0
            let current = self.queue.sync { self.deviceFormat?.sampleRate } ?? 0
            if rate > 0, abs(rate - current) > 1 { self.scheduleRestart() }
        }
        if AudioObjectAddPropertyListenerBlock(device, &address, .main, block) == noErr {
            sampleRateListener = block
        }
    }

    /// Changes come in bursts (AirPods connecting flips the output twice), so wait for
    /// things to settle before rebuilding.
    private func scheduleRestart(after delay: TimeInterval = 0.6) {
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.restartDevice() }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func restartDevice() {
        guard isRecording, let target = fileFormat else { return }
        tearDownDevice()
        queue.sync {
            expectedSampleTime = nil
            deviceFormat = nil
            converter = nil
            fillGapAfterRestart = true
        }
        do {
            let built = try buildDevice()
            let needsConversion = !StreamConversion.sameLayout(built.format, target)
            queue.sync {
                deviceFormat = built.format
                converter = needsConversion ? AVAudioConverter(from: built.format, to: target) : nil
            }
            try startIO()
            restartCount += 1
            restartAttempts = 0
            NSLog("Notetaker: System stream rebuilt on the new output (%.0f Hz)", built.format.sampleRate)
            onRestart?(nil)
        } catch {
            tearDownDevice()
            restartAttempts += 1
            NSLog("Notetaker: System stream restart failed: %@", error.localizedDescription)
            onRestart?(error)
            if restartAttempts < 5 { scheduleRestart(after: 2) }
        }
    }

    /// `--selftest` only: behave exactly as if the Mac's output had changed.
    func simulateOutputChangeForSelfTest() { scheduleRestart(after: 0.1) }

    // MARK: - Stop

    func stop() {
        guard isRecording else { return }
        isRecording = false
        restartWork?.cancel()
        restartWork = nil
        removeDefaultOutputListener()
        tearDownDevice()
        closeFile()
    }

    /// Undo the device side only. The file stays open.
    private func tearDownDevice() {
        removeSampleRateListener()
        if aggregateDeviceID.isValidObject {
            if let ioProcID {
                AudioDeviceStop(aggregateDeviceID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = AudioObjectID.unknownObject
        }
        ioProcID = nil

        if tapID.isValidObject {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID.unknownObject
        }
        outputDeviceID = AudioObjectID.unknownObject
    }

    private func closeFile() {
        // Flush and close the file by dropping the last reference.
        queue.sync {
            self.file = nil
            self.deviceFormat = nil
            self.converter = nil
        }
        onAudioBuffer = nil
        fileFormat = nil
        onLevel?(0)
    }

    private func removeDefaultOutputListener() {
        guard let block = defaultOutputListener else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(AudioObjectID.systemObject, &address, .main, block)
        defaultOutputListener = nil
    }

    private func removeSampleRateListener() {
        guard let block = sampleRateListener else { return }
        if aggregateDeviceID.isValidObject {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(aggregateDeviceID, &address, .main, block)
        }
        sampleRateListener = nil
    }

    deinit {
        removeDefaultOutputListener()
        tearDownDevice()
    }
}

// MARK: - Level metering

enum AudioLevel {
    /// Cheap peak level across all channels, 0...1.
    static func peak(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channels = buffer.floatChannelData else { return 0 }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return 0 }

        // Interleaved buffers expose every channel through a single pointer.
        let planeCount = buffer.format.isInterleaved ? 1 : Int(buffer.format.channelCount)
        let samplesPerPlane = buffer.format.isInterleaved
            ? frameCount * Int(buffer.format.channelCount)
            : frameCount

        var peak: Float = 0
        for plane in 0..<planeCount {
            let samples = channels[plane]
            for index in 0..<samplesPerPlane {
                peak = max(peak, abs(samples[index]))
            }
        }
        return min(peak, 1)
    }
}

/// Holds the loudest reading and lets one through about 15 times a second. The audio
/// side can call back 100+ times a second, and every one of those used to redraw the
/// window. Only ever touched from one audio thread at a time.
final class LevelThrottle: @unchecked Sendable {
    private let interval: Double
    private var held: Float = 0
    private var lastSent: Double = 0

    init(perSecond: Double = 15) { interval = 1 / perSecond }

    /// The level to show now, or nil when it is not time yet.
    func next(_ level: Float) -> Float? {
        held = max(held, level)
        let now = HostClock.seconds(mach_absolute_time())
        guard now - lastSent >= interval else { return nil }
        lastSent = now
        defer { held = 0 }
        return held
    }
}

/// Bringing audio from a device whose format changed mid-Meeting back to the format the
/// file was opened with.
enum StreamConversion {
    static func sameLayout(_ a: AVAudioFormat, _ b: AVAudioFormat) -> Bool {
        abs(a.sampleRate - b.sampleRate) < 1
            && a.channelCount == b.channelCount
            && a.isInterleaved == b.isInterleaved
            && a.commonFormat == b.commonFormat
    }

    static func convert(_ buffer: AVAudioPCMBuffer,
                        with converter: AVAudioConverter,
                        to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var handedOver = false
        var problem: NSError?
        let status = converter.convert(to: output, error: &problem) { _, inputStatus in
            if handedOver {
                inputStatus.pointee = .noDataNow
                return nil
            }
            handedOver = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }
}
