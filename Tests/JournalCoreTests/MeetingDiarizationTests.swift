import Foundation
import Testing
@testable import JournalCore

struct MeetingDiarizationTests {
    @Test func chunkRangesCutAtQuietestPauseInsideSearchWindow() {
        // 25 seconds of loud audio with a 1-second silence at 17..18s; target=20s, searchBack=5s -> cut around 17.5s.
        let sr = 100
        var samples = [Float](repeating: 0.8, count: 25 * sr)
        for i in (17 * sr)..<(18 * sr) {
            samples[i] = 0.0
        }
        let ranges = MeetingDiarization.chunkRanges(samples: samples, sampleRate: sr, targetSeconds: 20, searchBackSeconds: 5)
        #expect(ranges.count == 2)
        #expect(ranges[0].startSample == 0)
        #expect(ranges[0].endSeconds >= 17.0 && ranges[0].endSeconds <= 18.0)
        #expect(ranges[1].startSample == ranges[0].endSample)
        #expect(ranges[1].endSample == samples.count)
    }

    @Test func longRecordingReadsOnlyPauseWindowsAndKeepsContiguousOffsets() {
        let rate = 100
        let count = 3 * 3600 * rate
        var reads: [Range<Int>] = []
        let chunks = MeetingDiarization.chunkRanges(sampleCount: count, sampleRate: rate) { range in
            reads.append(range)
            return Array(repeating: 0, count: range.count)
        }
        #expect(reads.count == chunks.count - 1)
        #expect(reads.allSatisfy { $0.count == 30 * rate })
        #expect(chunks.first?.startSample == 0)
        #expect(chunks.last?.endSample == count)
        for (previous, next) in zip(chunks, chunks.dropFirst()) {
            #expect(previous.endSample == next.startSample)
            #expect(previous.durationSeconds == 599.9)
        }
    }

    @Test func trimHallucinationsDropsPastEndClampsAndBreaksLoops() {
        let segments = [
            TranscriptSegment(start: 1.0, end: 4.0, speakerID: "s0", text: "Bom dia pessoal."),
            TranscriptSegment(start: 4.0, end: 5.0, speakerID: "s0", text: "obrigado"),
            TranscriptSegment(start: 5.0, end: 6.0, speakerID: "s0", text: "obrigado"),
            TranscriptSegment(start: 6.0, end: 7.0, speakerID: "s0", text: "obrigado"), // 3rd repeat -> dropped
            TranscriptSegment(start: 8.5, end: 11.2, speakerID: "s1", text: "Fechado."), // clamped to 10.0
            TranscriptSegment(start: 10.0, end: 12.0, speakerID: "s1", text: "Fantasma"), // past end -> dropped
        ]
        let trimmed = MeetingDiarization.trimHallucinations(segments, chunkDuration: 10.0)
        #expect(trimmed.count == 4)
        #expect(trimmed.last?.text == "Fechado.")
        #expect(trimmed.last?.end == 10.0)
    }

    @Test func globalClusteringUnifiesSpeakersAcrossChunksAndAbsorbsTinyArtifacts() {
        let segs = [
            TranscriptSegment(start: 0, end: 12, speakerID: "c0_s0", text: "A1"),
            TranscriptSegment(start: 12, end: 24, speakerID: "c0_s1", text: "B1"),
            TranscriptSegment(start: 24, end: 24.3, speakerID: "c0_s1", text: "Sim"), // ultra-short unembedded
            TranscriptSegment(start: 600, end: 612, speakerID: "c1_s1", text: "A2"), // swapped ID in chunk 2!
            TranscriptSegment(start: 612, end: 624, speakerID: "c1_s0", text: "B2"),
            TranscriptSegment(start: 624, end: 627, speakerID: "c1_s2", text: "A_noisy"), // tiny noisy artifact (<10s, cos ~0.55 to A)
        ]
        let embs: [MeetingDiarization.TimedEmbedding] = [
            .init(segmentIndex: 0, chunkIndex: 0, localSpeakerID: "c0_s0", start: 0, end: 12, vector: [1, 0, 0]),
            .init(segmentIndex: 1, chunkIndex: 0, localSpeakerID: "c0_s1", start: 12, end: 24, vector: [0, 1, 0]),
            .init(segmentIndex: 3, chunkIndex: 1, localSpeakerID: "c1_s1", start: 600, end: 612, vector: [0.98, 0.05, 0]),
            .init(segmentIndex: 4, chunkIndex: 1, localSpeakerID: "c1_s0", start: 612, end: 624, vector: [0.05, 0.98, 0]),
            .init(segmentIndex: 5, chunkIndex: 1, localSpeakerID: "c1_s2", start: 624, end: 627, vector: [0.55, 0.0, 0.83]),
        ]

        let result = MeetingDiarization.cluster(segments: segs, embeddings: embs)
        #expect(result.speakerOrder == ["speaker_1", "speaker_2"])
        #expect(result.segments[0].speakerID == "speaker_1")
        #expect(result.segments[1].speakerID == "speaker_2")
        #expect(result.segments[2].speakerID == "speaker_2") // inherited from same localSpeakerID
        #expect(result.segments[3].speakerID == "speaker_1") // unified across chunk boundary
        #expect(result.segments[4].speakerID == "speaker_2")
        #expect(result.segments[5].speakerID == "speaker_1") // absorbed tiny artifact
    }

    @Test func briefSoundsCannotCreateVoicesOrChangeVoicePrints() {
        let segments = [
            TranscriptSegment(start: 0, end: 12, speakerID: "a", text: "First"),
            TranscriptSegment(start: 12, end: 12.6, speakerID: "noise", text: "Huh"),
            TranscriptSegment(start: 14, end: 14.7, speakerID: "b", text: "Sim"),
            TranscriptSegment(start: 17, end: 30, speakerID: "b", text: "Second"),
        ]
        let vectors: [[Float]] = [[1, 0, 0], [0, 0, 1], [0, 0, 1], [0, 1, 0]]
        let embeddings = segments.enumerated().map { i, segment in
            MeetingDiarization.TimedEmbedding(segmentIndex: i, localSpeakerID: segment.speakerID,
                                               start: segment.start, end: segment.end, vector: vectors[i])
        }
        for input in [embeddings, []] {
            let result = MeetingDiarization.cluster(segments: segments, embeddings: input)
            #expect(result.segments.map(\.speakerID) == ["speaker_1", "speaker_1", "speaker_2", "speaker_2"])
            #expect(result.segments.map(\.text) == segments.map(\.text))
            #expect(result.previewRanges["speaker_2"]?.start == 17)
            #expect(result.speakingSeconds["speaker_1"] == 12.6)
            if !input.isEmpty { #expect(result.centroids["speaker_1"] == vectors[0]) }
        }
    }

    @Test func emptyRecordingHasNoSpeaker() {
        let result = MeetingDiarization.cluster(segments: [], embeddings: [])
        #expect(result.speakerOrder.isEmpty)
    }

    @Test func distinctVoicesSurviveAShortExchange() {
        let segments = [
            TranscriptSegment(start: 0, end: 2, speakerID: "a", text: "How are you?"),
            TranscriptSegment(start: 2, end: 5, speakerID: "b", text: "Doing well, thanks."),
        ]
        let embeddings: [MeetingDiarization.TimedEmbedding] = [
            .init(segmentIndex: 0, localSpeakerID: "a", start: 0, end: 2, vector: [1, 0]),
            .init(segmentIndex: 1, localSpeakerID: "b", start: 2, end: 5, vector: [0, 1]),
        ]
        let result = MeetingDiarization.cluster(segments: segments, embeddings: embeddings)
        #expect(result.speakerOrder.count == 2)
    }

    @Test func noUsableSpeechKeepsTextWithoutEnrollingVoices() {
        let segments = (0..<4).map { i in
            TranscriptSegment(start: Double(i), end: Double(i) + 0.5, speakerID: "s\(i)", text: "Hmm")
        }
        let result = MeetingDiarization.cluster(segments: segments, embeddings: [])
        #expect(result.speakerOrder.count == 1)
        #expect(result.segments.count == segments.count)
        #expect(result.centroids.isEmpty)
        #expect(result.previewRanges.isEmpty)
    }

    @Test func chunkLabelsDisambiguateSimilarVoicesAndReuniteFragments() {
        let segments = ["a", "b", "a", "a"].enumerated().map { i, label in
            TranscriptSegment(start: Double(i * 15), end: Double(i * 15 + 12), speakerID: label, text: "Speech")
        }
        let vectors: [[Float]] = [[1, 0, 0], [0.55, 0.835, 0], [0.30, 0, 0.954], [0.55, 0.835, 0]]
        let embeddings = segments.enumerated().map { i, segment in
            MeetingDiarization.TimedEmbedding(segmentIndex: i, chunkIndex: i == 3 ? 1 : 0,
                                               localSpeakerID: segment.speakerID, start: segment.start,
                                               end: segment.end, vector: vectors[i])
        }
        let result = MeetingDiarization.cluster(segments: segments, embeddings: embeddings)
        #expect(result.segments.map(\.speakerID) == ["speaker_1", "speaker_2", "speaker_1", "speaker_2"])
    }

    @Test func mergeDualTracksDropsAcousticEchoesAndSortsChronologically() {
        let mic = [
            TranscriptSegment(start: 1.0, end: 4.0, speakerID: "speaker_0", text: "Eu acho que devemos lançar amanhã"),
            TranscriptSegment(start: 5.1, end: 8.9, speakerID: "speaker_0", text: "Concordo com o prazo de sexta"), // speaker bleed echo!
        ]
        let remote = [
            TranscriptSegment(start: 5.0, end: 9.0, speakerID: "speaker_1", text: "Concordo com o prazo de sexta feira"),
        ]
        let merged = MeetingDiarization.mergeDualTracks(micSegments: mic, remoteSegments: remote)
        #expect(merged.count == 2)
        #expect(merged[0].speakerID == "me")
        #expect(merged[1].speakerID == "speaker_1")
    }
}
