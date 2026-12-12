import Foundation
import AVFoundation

/// Records the **Mic stream** — Chris's side of the Meeting — from the default input.
///
/// The Scarlett 2i2 presents 4 input channels; the microphone is on channel 1, so we
/// take channel 1 only and write a mono file. The sample rate is whatever the hardware
/// reports at start time — never hard-coded.
///
/// When the audio hardware changes mid-Meeting (AirPods connect, a USB interface blips,
/// a monitor wakes) macOS stops the engine. The recorder builds a fresh engine on the
/// new input and keeps writing into the same file, converting if the new input runs at
/// a different rate, and fills the seconds it was away with silence so the file stays
/// on real time. The Meeting never stops because of it.
final class MicStreamRecorder {

    private var engine = AVAudioEngine()
    private var configurationObserver: NSObjectProtocol?
    private var restartWork: DispatchWorkItem?
    private var restartAttempts = 0

    // Everything the tap reads sits behind `stateLock`; the tap runs on an audio thread
    // and Start / Stop / a restart run on the main thread.
    private let stateLock = NSLock()
    private var file: AVAudioFile?
    /// What the file is written in: one channel at the rate the hardware had at Start.
    private var monoFormat: AVAudioFormat?
    /// One channel at whatever rate the current input runs at.
    private var inputMonoFormat: AVAudioFormat?
    /// Only when the current input's rate no longer matches the file's.
    private var converter: AVAudioConverter?
    private var lastEndHostSeconds: Double?
    private var fillGapAfterRestart = false
    private var storedOnLevel: ((Float) -> Void)?
    private var storedOnAudioBuffer: ((AVAudioPCMBuffer) -> Void)?
    private let meter = LevelThrottle()

    private(set) var isRecording = false
    /// How many times the input had to be reconnected during this Meeting.
    private(set) var restartCount = 0

    /// The wall-clock moment the very first buffer of audio actually arrived, taken from
    /// the tap's own `AVAudioTime`. `nil` means this stream never delivered any audio.
    var firstBufferDate: Date? { firstBufferLock.withLock { storedFirstBufferDate } }
    /// The same moment as a mach host time, for anyone who wants the raw reading.
    var firstBufferHostTime: UInt64? { firstBufferLock.withLock { storedFirstBufferHostTime } }

    private let firstBufferLock = NSLock()
    private var storedFirstBufferDate: Date?
    private var storedFirstBufferHostTime: UInt64?

    /// Called on an audio thread with a 0...1 level of the channel actually being
    /// recorded, about 15 times a second.
    var onLevel: ((Float) -> Void)? {
        get { stateLock.withLock { storedOnLevel } }
        set { stateLock.withLock { storedOnLevel = newValue } }
    }
    /// Called on an audio thread with the same mono buffer that just went to the file, so
    /// live text can listen in without a second tap. Must be cheap and must not throw.
    var onAudioBuffer: ((AVAudioPCMBuffer) -> Void)? {
        get { stateLock.withLock { storedOnAudioBuffer } }
        set { stateLock.withLock { storedOnAudioBuffer = newValue } }
    }

    /// The format this stream is actually writing: one channel at the hardware's own rate.
    /// Live text builds its converter from this and never from a guessed rate. It never
    /// changes during a Meeting, even across a reconnect.
    var streamFormat: AVAudioFormat? { stateLock.withLock { monoFormat } }

    /// Called on the main thread after the input had to be reconnected mid-Meeting. `nil`
    /// means it came back; an error means it could not (it keeps trying a few more times).
    var onRestart: ((Error?) -> Void)?

    func start(writingTo url: URL) throws {
        guard !isRecording else { return }

        firstBufferLock.withLock {
            storedFirstBufferDate = nil
            storedFirstBufferHostTime = nil
        }

        engine = AVAudioEngine()
        let hardwareFormat = engine.inputNode.inputFormat(forBus: 0)

        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
            throw CoreAudioError("No microphone input is available (the default input reported an empty format).")
        }

        // One channel out, at the hardware's own rate.
        guard let mono = Self.mono(at: hardwareFormat.sampleRate) else {
            throw CoreAudioError("Could not prepare the Mic stream format.")
        }

        let audioFile = try AVAudioFile(
            forWriting: url,
            settings: mono.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        stateLock.withLock {
            file = audioFile
            monoFormat = mono
            inputMonoFormat = mono
            converter = nil
            lastEndHostSeconds = nil
            fillGapAfterRestart = false
        }
        restartCount = 0
        restartAttempts = 0

        do {
            try startEngine(hardwareFormat: hardwareFormat)
        } catch {
            // Undo everything, or the tap stays installed and the next Start crashes.
            tearDownEngine()
            stateLock.withLock {
                file = nil
                monoFormat = nil
                inputMonoFormat = nil
            }
            throw error
        }
        isRecording = true
    }

    /// Install the tap on the current engine, watch it for hardware changes, start it.
    private func startEngine(hardwareFormat: AVAudioFormat) throws {
        let currentEngine = engine
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: currentEngine,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleRestart()
        }

        currentEngine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: hardwareFormat) { [weak self] buffer, when in
            self?.handle(buffer, at: when)
        }

        currentEngine.prepare()
        try currentEngine.start()
    }

    private func tearDownEngine() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    // MARK: - Audio arriving (audio thread)

    private func handle(_ buffer: AVAudioPCMBuffer, at when: AVAudioTime) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let currentFile = file, let target = monoFormat, let inputMono = inputMonoFormat else { return }

        noteFirstBuffer(when)

        let hostSeconds = when.isHostTimeValid
            ? HostClock.seconds(when.hostTime)
            : HostClock.seconds(mach_absolute_time())

        // The input was reconnected: fill the seconds it was away so Chris's lines stay
        // lined up with the far side's.
        if fillGapAfterRestart {
            fillGapAfterRestart = false
            if let lastEnd = lastEndHostSeconds {
                let gap = hostSeconds - lastEnd
                if gap > 0.01, gap < 3600 { writeSilence(seconds: gap, into: currentFile, format: target) }
            }
        }

        guard let monoBuffer = MicStreamRecorder.firstChannel(of: buffer, as: inputMono) else { return }

        // Meter what is actually recorded (channel 1), not every channel the interface has.
        if let level = meter.next(AudioLevel.peak(of: monoBuffer)) { storedOnLevel?(level) }

        let toWrite: AVAudioPCMBuffer?
        if let converter {
            toWrite = StreamConversion.convert(monoBuffer, with: converter, to: target)
        } else {
            toWrite = monoBuffer
        }
        if let toWrite {
            try? currentFile.write(from: toWrite)
            storedOnAudioBuffer?(toWrite)
        }
        lastEndHostSeconds = hostSeconds + Double(buffer.frameLength) / buffer.format.sampleRate
    }

    private func writeSilence(seconds: Double, into file: AVAudioFile, format: AVAudioFormat) {
        var toFill = AVAudioFrameCount((seconds * format.sampleRate).rounded())
        while toFill > 0 {
            let chunk = min(toFill, 48_000)
            if let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) {
                silence.frameLength = chunk   // zero-initialised
                try? file.write(from: silence)
            }
            toFill -= chunk
        }
    }

    // MARK: - Hardware changes

    /// Changes come in bursts, so wait for things to settle before rebuilding.
    private func scheduleRestart(after delay: TimeInterval = 0.6) {
        guard isRecording else { return }
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.restart() }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func restart() {
        guard isRecording else { return }
        tearDownEngine()
        stateLock.withLock { fillGapAfterRestart = true }

        // A fresh engine picks up whatever the Mac's default input is now.
        engine = AVAudioEngine()
        let hardwareFormat = engine.inputNode.inputFormat(forBus: 0)
        do {
            guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0,
                  let inputMono = Self.mono(at: hardwareFormat.sampleRate) else {
                throw CoreAudioError("No microphone input is available right now.")
            }
            stateLock.withLock {
                inputMonoFormat = inputMono
                if let target = monoFormat, !StreamConversion.sameLayout(inputMono, target) {
                    converter = AVAudioConverter(from: inputMono, to: target)
                } else {
                    converter = nil
                }
            }
            try startEngine(hardwareFormat: hardwareFormat)
            restartCount += 1
            restartAttempts = 0
            NSLog("Notetaker: Mic stream reconnected (%.0f Hz, %d channels)",
                  hardwareFormat.sampleRate, hardwareFormat.channelCount)
            onRestart?(nil)
        } catch {
            tearDownEngine()
            restartAttempts += 1
            NSLog("Notetaker: Mic stream reconnect failed: %@", error.localizedDescription)
            onRestart?(error)
            if restartAttempts < 5 { scheduleRestart(after: 2) }
        }
    }

    /// `--selftest` only: behave exactly as if macOS had reported a hardware change.
    func simulateHardwareChangeForSelfTest() { scheduleRestart(after: 0.1) }

    func stop() {
        guard isRecording else { return }
        isRecording = false
        restartWork?.cancel()
        restartWork = nil

        tearDownEngine()

        let levelCallback: ((Float) -> Void)? = stateLock.withLock {
            storedOnAudioBuffer = nil
            file = nil          // closes and flushes the file
            monoFormat = nil
            inputMonoFormat = nil
            converter = nil
            return storedOnLevel
        }
        levelCallback?(0)
    }

    /// Stamp the moment the first buffer arrived — this is what the two streams get aligned on.
    private func noteFirstBuffer(_ when: AVAudioTime) {
        firstBufferLock.lock()
        defer { firstBufferLock.unlock() }
        guard storedFirstBufferDate == nil else { return }
        let hostTime = when.isHostTimeValid ? when.hostTime : mach_absolute_time()
        storedFirstBufferHostTime = hostTime
        storedFirstBufferDate = HostClock.date(forHostTime: hostTime)
    }

    private static func mono(at sampleRate: Double) -> AVAudioFormat? {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)
    }

    /// Pull channel 1 out of a (possibly multi-channel) hardware buffer into a mono buffer.
    private static func firstChannel(of buffer: AVAudioPCMBuffer,
                                     as monoFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frameCount = buffer.frameLength
        guard frameCount > 0,
              let source = buffer.floatChannelData,
              let output = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: frameCount),
              let destination = output.floatChannelData
        else { return nil }

        output.frameLength = frameCount
        let channelCount = Int(buffer.format.channelCount)

        if buffer.format.isInterleaved {
            let samples = source[0]
            for frame in 0..<Int(frameCount) {
                destination[0][frame] = samples[frame * channelCount]
            }
        } else {
            destination[0].update(from: source[0], count: Int(frameCount))
        }
        return output
    }

    deinit {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
    }
}
