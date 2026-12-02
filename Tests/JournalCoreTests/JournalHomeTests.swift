import Testing
@testable import JournalCore

struct JournalHomeTests {
    @Test func movesAnIndexedFolderOutOfSpotlightsReach() {
        #expect(JournalHome.step(home: .folder, hiddenExists: false) == .moveThenLink)
    }

    @Test func linksAFreshInstallSoItIsNeverIndexed() {
        #expect(JournalHome.step(home: .missing, hiddenExists: false) == .link)
        #expect(JournalHome.step(home: .missing, hiddenExists: true) == .link)
    }

    @Test func leavesALinkAlone() {
        #expect(JournalHome.step(home: .link, hiddenExists: true) == .keep)
        #expect(JournalHome.step(home: .link, hiddenExists: false) == .keep)
    }

    /// Two real journals: merging them is her call, so the visible one keeps recording.
    @Test func neverOverwritesAHiddenJournal() {
        #expect(JournalHome.step(home: .folder, hiddenExists: true) == .keep)
    }

    @Test func leavesAFileInTheWayAlone() {
        #expect(JournalHome.step(home: .file, hiddenExists: false) == .keep)
    }
}
