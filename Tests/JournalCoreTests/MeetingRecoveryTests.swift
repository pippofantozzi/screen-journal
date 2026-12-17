import Foundation
import Testing
@testable import JournalCore

struct MeetingRecoveryTests {
    @Test func everyUnfinishedStageResumesAtLaunch() {
        let resumable: [MeetingStatus] = [.recording, .pendingTranscription, .transcribing, .matchingSpeakers, .analyzing]
        #expect(resumable.filter(\.resumesAtLaunch) == resumable)
        #expect(MeetingStatus.ready.resumesAtLaunch == false)
        #expect(MeetingStatus.failed(stage: "analyze", message: "x").resumesAtLaunch == false)
    }

    @Test func chunkCheckpointNameChangesWithTrackRangeAndLanguage() {
        let base = TranscriptChunkKey(track: .remote, startSample: 0, endSample: 9_600_000, language: .portuguese)
        #expect(base.filename == "mai-2.5-remote-0-9600000-portuguese.json")
        let variants = [
            TranscriptChunkKey(track: .mic, startSample: 0, endSample: 9_600_000, language: .portuguese),
            TranscriptChunkKey(track: .remote, startSample: 1, endSample: 9_600_000, language: .portuguese),
            TranscriptChunkKey(track: .remote, startSample: 0, endSample: 9_600_001, language: .portuguese),
            TranscriptChunkKey(track: .remote, startSample: 0, endSample: 9_600_000, language: .english),
        ]
        #expect(Set(variants.map(\.filename) + [base.filename]).count == 5)
    }

    @Test func aTranscribedMeetingSkipsStraightToNotes() {
        var record = MeetingRecord(id: "m1", title: "Sync", startedAt: Date(timeIntervalSince1970: 0))
        #expect(record.hasIdentifiedSpeakers == false)
        record.segments = [TranscriptSegment(start: 0, end: 1, speakerID: "speaker_1", text: "Olá")]
        record.speakers = [SpeakerSlot(rawID: "speaker_1", label: "Person 1")]
        #expect(record.hasIdentifiedSpeakers)
    }
}
