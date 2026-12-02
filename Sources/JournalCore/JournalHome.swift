/// `~/ScreenJournal` is a link into a `.noindex` folder, so Spotlight never fills her searches with journal files.
/// Decides what launch does to get there from whatever is on disk.
public enum JournalHome {
    /// What sits at `~/ScreenJournal`.
    public enum Entry: Equatable, Sendable { case missing, folder, link, file }

    public enum Step: Equatable, Sendable {
        case keep
        case link
        case moveThenLink
    }

    public static func step(home: Entry, hiddenExists: Bool) -> Step {
        switch home {
        case .missing: .link
        case .folder: hiddenExists ? .keep : .moveThenLink
        case .link, .file: .keep
        }
    }
}
