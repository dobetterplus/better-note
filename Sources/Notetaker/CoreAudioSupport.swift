import Foundation
import AudioToolbox
import CoreAudio

/// Small, self-contained Core Audio property helpers.
/// Modelled on the recipe in insidegui/AudioCap (CoreAudioUtils.swift).
struct CoreAudioError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension AudioObjectID {
    static let systemObject = AudioObjectID(kAudioObjectSystemObject)
    static let unknownObject = AudioObjectID(kAudioObjectUnknown)

    var isValidObject: Bool { self != AudioObjectID.unknownObject }

    /// Generic single-value property read.
    func readValue<T>(_ selector: AudioObjectPropertySelector,
                      scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                      defaultValue: T) throws -> T {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize = UInt32(MemoryLayout<T>.size)
        var value = defaultValue
        let err = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(self, &address, 0, nil, &dataSize, ptr)
        }
        guard err == noErr else {
            throw CoreAudioError("Core Audio property \(selector) read failed (\(err))")
        }
        return value
    }

    /// Generic CFString property read.
    func readString(_ selector: AudioObjectPropertySelector) throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize = UInt32(MemoryLayout<CFString?>.size)
        var value: CFString? = nil
        let err = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(self, &address, 0, nil, &dataSize, ptr)
        }
        guard err == noErr, let value else {
            throw CoreAudioError("Core Audio string property \(selector) read failed (\(err))")
        }
        return value as String
    }

    /// `kAudioHardwarePropertyDefaultOutputDevice`: the device the Mac plays meeting audio
    /// through (System Settings, Sound, Output). Not the "system output" device, which is
    /// the one alert sounds use and can be set to something else entirely.
    static func defaultOutputDevice() throws -> AudioDeviceID {
        try AudioObjectID.systemObject.readValue(
            kAudioHardwarePropertyDefaultOutputDevice,
            defaultValue: AudioObjectID.unknownObject
        )
    }

    /// `kAudioDevicePropertyDeviceUID`.
    func deviceUID() throws -> String { try readString(kAudioDevicePropertyDeviceUID) }

    /// `kAudioTapPropertyFormat` — the audio format the tap will hand us.
    func tapStreamDescription() throws -> AudioStreamBasicDescription {
        try readValue(kAudioTapPropertyFormat, defaultValue: AudioStreamBasicDescription())
    }

    /// `kAudioHardwarePropertyTranslatePIDToProcessObject` — turn a unix pid into an audio process object.
    static func processObject(forPID pid: pid_t) throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var qualifier = pid
        let qualifierSize = UInt32(MemoryLayout<pid_t>.size)
        var objectID = AudioObjectID.unknownObject
        var dataSize = UInt32(MemoryLayout<AudioObjectID>.size)

        let err = withUnsafeMutablePointer(to: &qualifier) { qualifierPtr in
            AudioObjectGetPropertyData(
                AudioObjectID.systemObject, &address,
                qualifierSize, qualifierPtr,
                &dataSize, &objectID
            )
        }
        guard err == noErr, objectID.isValidObject else {
            throw CoreAudioError("Could not translate pid \(pid) to an audio process object (\(err))")
        }
        return objectID
    }
}
