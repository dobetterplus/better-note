import Foundation

/// The few things a person can change without touching code. Each one is a plain value in
/// the app's preferences, so it can be set from Terminal, for example:
///
///     defaults write com.chriscordon.notetaker speakerName "Sam"
///     defaults write com.chriscordon.notetaker meetingsFolder "$HOME/Documents/Calls"
///
/// (Use your own bundle ID if you changed it in build.sh.) Quit and reopen the app after.
enum NotetakerSettings {

    static let speakerNameKey = "speakerName"
    static let meetingsFolderKey = "meetingsFolder"
    static let playbookFileKey = "playbookFile"
    static let roadFootageFolderKey = "roadFootageFolder"

    private static var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    private static func configuredPath(_ key: String) -> String? {
        guard let raw = UserDefaults.standard.string(forKey: key) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : (trimmed as NSString).expandingTildeInPath
    }

    /// How your side of the call is labelled in transcripts and prompts. Defaults to the
    /// first word of your Mac account's full name, or "Me" if there is none.
    static var speakerName: String {
        if let raw = UserDefaults.standard.string(forKey: speakerNameKey) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        let first = NSFullUserName().split(separator: " ").first.map(String.init) ?? ""
        return first.isEmpty ? "Me" : first
    }

    /// Where Meeting folders are saved.
    static var meetingsRoot: URL {
        if let path = configuredPath(meetingsFolderKey) {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return home.appendingPathComponent("Documents/Better Note", isDirectory: true)
    }

    /// The Copilot's optional list of questions. Nil means none is set.
    static var playbookURL: URL? {
        configuredPath(playbookFileKey).map { URL(fileURLWithPath: $0) }
    }

    /// True only when a playbook file has been set (so the panel can say if it is missing).
    static var playbookIsExpected: Bool { playbookURL != nil }

    /// The playbook path as the panel shows it.
    static var playbookDisplayPath: String {
        guard let path = playbookURL?.path else { return "(none set)" }
        let prefix = home.path + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    /// Where videos dropped in the road-capture inbox are routed (not transcribed).
    static var roadFootageFolder: URL {
        if let path = configuredPath(roadFootageFolderKey) {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return home.appendingPathComponent("Movies/Better Note Road Footage", isDirectory: true)
    }
}
