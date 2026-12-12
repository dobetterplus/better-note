import Foundation
import ScreenCaptureKit

/// Puts up Apple's own "choose what to share" sheet and hands back what Chris picked.
///
/// Apple's picker is used instead of a list of our own for one practical reason: an app
/// that reaches for the screen without it gets a "requesting to bypass the system private
/// window picker" alert once a month, in the middle of whatever is going on at the time.
/// Going through this sheet avoids that entirely.
///
/// Only one window or one whole screen can be chosen, and Notetaker's own windows are kept
/// out of the list so it can never end up watching itself.
@MainActor
final class ScreenPicker: NSObject {

    static let shared = ScreenPicker()

    /// What came back from the sheet.
    enum Choice {
        case picked(SCContentFilter)
        case cancelled
        case failed(String)
    }

    private var waiting: ((Choice) -> Void)?
    private var isObserving = false

    private override init() { super.init() }

    /// Show the sheet and call back once with what happened. Pass the live stream when a
    /// capture is already running so the choice updates that capture instead of starting
    /// a second one.
    func present(for stream: SCStream? = nil, then handler: @escaping (Choice) -> Void) {
        // A second ask replaces the first; the older one is told nothing was chosen.
        waiting?(.cancelled)
        waiting = handler

        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleWindow, .singleDisplay]
        if let ownBundleID = Bundle.main.bundleIdentifier {
            configuration.excludedBundleIDs = [ownBundleID]
        }
        configuration.allowsChangingSelectedContent = true
        picker.defaultConfiguration = configuration

        if !isObserving {
            picker.add(self)
            isObserving = true
        }
        // The sheet does not appear at all unless the picker is marked active first.
        picker.isActive = true

        if let stream {
            picker.setConfiguration(configuration, for: stream)
            picker.present(for: stream)
        } else {
            picker.present()
        }
    }

    private func finish(_ choice: Choice) {
        let handler = waiting
        waiting = nil
        handler?(choice)
    }
}

extension ScreenPicker: SCContentSharingPickerObserver {

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker,
                                          didUpdateWith filter: SCContentFilter,
                                          for stream: SCStream?) {
        Task { @MainActor in self.finish(.picked(filter)) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker,
                                          didCancelFor stream: SCStream?) {
        Task { @MainActor in self.finish(.cancelled) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        let reason = error.localizedDescription
        Task { @MainActor in self.finish(.failed(reason)) }
    }
}
