import Foundation
import Testing
@testable import JournalCore

struct MeetingTests {
    private let utc = TimeZone(identifier: "UTC")!

    @Test func folderIDProducesReadableTimestampAndSlug() {
        let date = Date(timeIntervalSince1970: 1_764_340_200) // 2025-11-28 14:30:00 UTC
        let id = MeetingRecord.folderID(startedAt: date, appName: "Google Meet", title: "Revisão Q4 — Produto", timeZone: utc)
        #expect(id == "2025-11-28-1430-revisao-q4-produto")
    }

    @Test func assigningSpeakerCascadesIntoActionItemsAndMarkdown() {
        let anaID = UUID()
        let record = MeetingRecord(
            id: "2026-11-28-1430-sync",
            title: "Product Sync",
            startedAt: Date(timeIntervalSince1970: 1_764_340_200),
            durationSeconds: 900,
            appName: "Google Meet",
            status: .ready,
            speakers: [
                SpeakerSlot(rawID: "me", label: "You", isMe: true, speakingSeconds: 300),
                SpeakerSlot(rawID: "speaker_1", label: "Person 1", speakingSeconds: 600),
            ],
            segments: [
                TranscriptSegment(start: 10, end: 25, speakerID: "speaker_1", text: "Vamos fechar o escopo hoje."),
            ],
            analysis: MeetingAnalysis(
                title: "Product Sync",
                tldr: "Person 1 propôs fechar o escopo hoje.",
                decisions: [.init(text: "Person 1 vai aprovar o design.", timestampSeconds: 10)],
                actionItems: [.init(ownerSpeakerID: "speaker_1", ownerName: "Person 1", task: "Enviar link para Person 10 e revisar", due: "Friday", timestampSeconds: 15)],
                topics: [.init(title: "Escopo", summary: "Person 1 detalhou o roadmap.", timestampSeconds: 10)]
            )
        )

        let updated = record.assigning(speakerID: "speaker_1", personID: anaID, displayName: "Ana Silva")
        #expect(updated.displayName(for: "speaker_1") == "Ana Silva")
        #expect(updated.analysis?.tldr == "Ana Silva propôs fechar o escopo hoje.")
        #expect(updated.analysis?.decisions.first?.text == "Ana Silva vai aprovar o design.")
        // Whole-word replacement must not clobber "Person 10".
        #expect(updated.analysis?.actionItems.first?.ownerName == "Ana Silva")
        #expect(updated.analysis?.actionItems.first?.task == "Enviar link para Person 10 e revisar")

        let notes = updated.notesMarkdown(timeZone: utc)
        #expect(notes.contains("# Product Sync"))
        #expect(notes.contains("- [ ] **Ana Silva:** Enviar link para Person 10 e revisar (due: Friday) [00:15]"))
        let transcript = updated.transcriptMarkdown(timeZone: utc)
        #expect(transcript.contains("**[00:10] Ana Silva:** Vamos fechar o escopo hoje."))
    }

    @Test func mergingSplitSpeakersCombinesSegmentsAndEmbeddings() {
        let record = MeetingRecord(
            id: "m1",
            title: "Call",
            startedAt: Date(timeIntervalSince1970: 1_000),
            speakers: [
                SpeakerSlot(rawID: "speaker_1", label: "Person 1", displayName: "Bruno", embedding: [1, 0], speakingSeconds: 100),
                SpeakerSlot(rawID: "speaker_2", label: "Person 2", embedding: [0, 1], speakingSeconds: 100),
            ],
            segments: [
                TranscriptSegment(start: 0, end: 10, speakerID: "speaker_1", text: "Oi"),
                TranscriptSegment(start: 10, end: 20, speakerID: "speaker_2", text: "Tudo bem"),
            ],
            analysis: MeetingAnalysis(
                title: "Call",
                tldr: "Person 2 confirmou a entrega.",
                actionItems: [.init(ownerSpeakerID: "speaker_2", ownerName: "Person 2", task: "Publicar release")]
            )
        )

        let merged = record.merging(sourceSpeakerID: "speaker_2", into: "speaker_1")
        #expect(merged.speakers.count == 1)
        #expect(merged.speakers[0].speakingSeconds == 200)
        #expect(merged.segments.allSatisfy { $0.speakerID == "speaker_1" })
        #expect(merged.analysis?.tldr == "Bruno confirmou a entrega.")
        #expect(merged.analysis?.actionItems.first?.ownerSpeakerID == "speaker_1")
        #expect(merged.analysis?.actionItems.first?.ownerName == "Bruno")
    }

    @Test func applyingAnalysisMapsSpeakerGuessesAndUpdatesGenericTitle() {
        let bruno = Person(name: "Bruno Costa", aliases: ["Bruno"])
        let dir = PeopleDirectory(people: [bruno])
        let record = MeetingRecord(
            id: "m1",
            title: "Google Meet",
            startedAt: Date(timeIntervalSince1970: 1_000),
            appName: "Google Meet",
            speakers: [
                SpeakerSlot(rawID: "speaker_1", label: "Person 1"),
                SpeakerSlot(rawID: "speaker_2", label: "Person 2"),
            ]
        )
        let analysis = MeetingAnalysis(
            title: "Planejamento de Q4",
            tldr: "Resumo",
            speakerGuesses: [
                .init(speakerID: "speaker_1", suggestedName: "Bruno", confidence: 0.9, reason: "Named at 00:30"),
                .init(speakerID: "speaker_2", suggestedName: "Gabi Moraes", confidence: 0.85, reason: "Visible in Meet tile"),
            ]
        )

        let updated = record.applying(analysis: analysis, directory: dir)
        #expect(updated.title == "Planejamento de Q4")
        #expect(updated.speaker(for: "speaker_1")?.suggestedPersonID == bruno.id)
        #expect(updated.speaker(for: "speaker_1")?.suggestedName == "Bruno Costa")
        #expect(updated.speaker(for: "speaker_2")?.suggestedPersonID == nil)
        #expect(updated.speaker(for: "speaker_2")?.suggestedName == "Gabi Moraes")
    }

    @Test func anImportedRecordingIsOneMixedTrackNamedAfterItsFileAndWaitsToBeTranscribed() {
        let recordedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let record = MeetingRecord.imported(
            id: "m1", file: URL(fileURLWithPath: "/tmp/Weekly sync.MP3"),
            recordedAt: recordedAt, durationSeconds: 90, language: .english
        )
        #expect(record.title == "Weekly sync")
        #expect(record.audioFilename == "audio.mp3")
        #expect(!record.isStereoDualTrack)
        #expect(record.status == .pendingTranscription)
        #expect(record.status.resumesAtLaunch)
        #expect(record.endedAt == recordedAt.addingTimeInterval(90))
        #expect(record.language == .english)
    }

    @Test func samplesASpeakersLongestTurnsInOrder() {
        var record = MeetingRecord(id: "m1", title: "Call", startedAt: Date(timeIntervalSince1970: 0))
        record.segments = [
            TranscriptSegment(start: 0, end: 1, speakerID: "speaker_1", text: "Oi"),
            TranscriptSegment(start: 1, end: 30, speakerID: "speaker_2", text: "Outra voz"),
            TranscriptSegment(start: 30, end: 33, speakerID: "speaker_1", text: "Curta"),
            TranscriptSegment(start: 40, end: 60, speakerID: "speaker_1", text: "Longa"),
            TranscriptSegment(start: 70, end: 74, speakerID: "speaker_1", text: "Média"),
        ]
        #expect(record.voiceSamples(of: "speaker_1") == [30...33, 40...45, 70...74])
        #expect(record.voiceSamples(of: "speaker_9").isEmpty)
    }
}
