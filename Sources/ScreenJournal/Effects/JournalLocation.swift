import Foundation
import JournalCore
import os

/// Where the journal is on disk: the real folder ends in `.noindex`, which Spotlight skips, and `~/ScreenJournal` links to it
/// so she, Claude Code and the autopilot job keep using the same path.
enum JournalLocation {
    static let link = FileManager.default.homeDirectoryForCurrentUser.appending(path: "ScreenJournal")
    static let hidden = URL.applicationSupportDirectory.appending(path: "ScreenJournal/Journal.noindex")
    private static let log = Logger(subsystem: "com.filippofantozzi.ScreenJournal", category: "journal-location")

    /// The real folder behind the link, so the app's own reads and writes never depend on following it.
    static var root: URL { link.resolvingSymlinksInPath() }

    /// Runs at launch, before anything opens a journal file. On failure the journal stays where it was.
    static func settle() {
        let step = JournalHome.step(home: entry(at: link), hiddenExists: FileManager.default.fileExists(atPath: hidden.path))
        do {
            switch step {
            case .keep: return
            case .link: try makeLink()
            case .moveThenLink: try moveThenLink()
            }
            log.info("Journal settled: \(String(describing: step), privacy: .public)")
        } catch {
            log.error("Journal stayed put: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func makeLink() throws {
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: hidden)
    }

    private static func moveThenLink() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: hidden.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: link, to: hidden)
        do {
            try fm.createSymbolicLink(at: link, withDestinationURL: hidden)
        } catch {
            try fm.moveItem(at: hidden, to: link)
            throw error
        }
    }

    private static func entry(at url: URL) -> JournalHome.Entry {
        guard let type = try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType else { return .missing }
        switch type {
        case .typeSymbolicLink: return .link
        case .typeDirectory: return .folder
        default: return .file
        }
    }
}
