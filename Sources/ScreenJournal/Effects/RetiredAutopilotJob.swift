import Foundation

/// The daily `claude -p /autopilot` launchd job an older guide had Claude install. The app no longer runs Claude on a schedule,
/// so launch unloads and deletes it wherever it was set up.
enum RetiredAutopilotJob {
    static let label = "com.screenjournal.autopilot"

    static func remove() {
        let plist = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/LaunchAgents/\(label).plist")
        guard FileManager.default.fileExists(atPath: plist.path) else { return }
        _ = Command.run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"], timeout: 5)
        try? FileManager.default.removeItem(at: plist)
    }
}
