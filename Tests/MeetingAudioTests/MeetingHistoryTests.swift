import Foundation
import JournalCore
import Testing
@testable import ScreenJournal

struct MeetingHistoryTests {
    @Test func freshProcessingLeavesSavedMeetingIntactWhenAudioCannotBeDecoded() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        var record = MeetingRecord(id: "past", title: "Standup", startedAt: Date(), audioFilename: "audio.m4a", status: .ready)
        record.speakers = [SpeakerSlot(rawID: "speaker_1", label: "Person 1", displayName: "Ana")]
        record.segments = [TranscriptSegment(start: 0, end: 2, speakerID: "speaker_1", text: "Hello")]
        try store.saveMeeting(record)
        try Data("invalid audio".utf8).write(to: store.audioURL(for: record.id))
        let original = try Data(contentsOf: store.jsonURL(for: record.id))
        let pipeline = MeetingPipeline(meetingStore: store, journalStore: JournalStore(root: root), gateway: SpeechGateway(key: ""))
        let result = await pipeline.process(meetingID: record.id, reprocess: true)
        guard case .failure = result else {
            Issue.record("Invalid recording replaced a completed meeting")
            return
        }
        #expect(try Data(contentsOf: store.jsonURL(for: record.id)) == original)
        #expect(store.loadMeeting(id: record.id)?.status == .ready)
    }

    @Test @MainActor func renameUpdatesOneMeetingAndKeepsSelection() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        for id in ["first", "second"] {
            try store.saveMeeting(MeetingRecord(id: id, title: id, startedAt: Date(), status: .ready))
        }
        let controller = MeetingController(journalStore: JournalStore(root: root))
        controller.selectedMeetingID = "first"
        controller.renameMeeting(id: "first", title: "  Standup  ")
        #expect(controller.selectedMeeting?.title == "Standup")
        #expect(store.loadMeeting(id: "first")?.title == "Standup")
        #expect(controller.meetings.first { $0.id == "second" }?.title == "second")
    }

    @Test func dailyLinksIncludeOnlyReadyMeetingsInLocalTimeNewestFirst() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let midnight = Calendar.current.startOfDay(for: Date())
        let day = DayStamp(midnight, in: store.timeZone).string
        for (id, seconds, status) in [("past", -1, MeetingStatus.ready), ("first", 0, .ready),
                                      ("last", 30, .ready), ("pending", 60, .transcribing)] {
            let record = MeetingRecord(id: id, title: "Title \(id)", startedAt: midnight.addingTimeInterval(Double(seconds)),
                                       durationSeconds: 42, status: status)
            try store.saveMeeting(record)
        }
        let links = store.meetings(onDay: day)
        #expect(links.map(\.id) == ["last", "first"])
        #expect(links.first?.title == "Title last")
        #expect(links.first?.durationSeconds == 42)
    }

    @Test func retentionOnlyRemovesExpiredReadyAudioAndPreservesWrittenNotes() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        for (id, days, status) in [("old", 8, MeetingStatus.ready), ("recent", 7, .ready), ("pending", 9, .transcribing)] {
            let record = MeetingRecord(id: id, title: id, startedAt: now.addingTimeInterval(-86_400 * Double(days)),
                                       status: status, segments: [.init(start: 0, end: 2, speakerID: "A", text: "Hello")],
                                       analysis: .init(title: id, tldr: "Meeting"))
            try store.saveMeeting(record)
            try Data([1]).write(to: store.audioURL(for: id))
        }
        let documents = [store.notesURL(for: "old"), store.transcriptURL(for: "old")]
        for file in documents { try Data("Edited".utf8).write(to: file) }
        await store.purgeExpiredAudio(keepDays: 7, now: now)
        let old = try #require(store.loadMeeting(id: "old"))
        #expect(old.audioFilename == nil)
        #expect(old.segments.first?.text == "Hello")
        #expect(!FileManager.default.fileExists(atPath: store.audioURL(for: "old").path))
        for file in documents { #expect(try Data(contentsOf: file) == Data("Edited".utf8)) }
        for id in ["recent", "pending"] { #expect(FileManager.default.fileExists(atPath: store.audioURL(for: id).path)) }
    }
}
