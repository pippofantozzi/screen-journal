import Foundation
import Testing
@testable import JournalCore

struct MeetingPromptsTests {
    @Test func maiRequestEnablesDiarizationAndZeroRetention() throws {
        let data = try Transcription.request(
            audio: Data([1, 2, 3]),
            mediaType: "audio/mp4",
            words: ["Forgia", "Ana"],
            language: .portuguese,
            diarize: true
        )
        let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let options = try #require(obj["providerOptions"] as? [String: Any])
        let azure = try #require(options["azure"] as? [String: Any])
        let gateway = try #require(options["gateway"] as? [String: Any])
        #expect((azure["diarization"] as? [String: Bool])?["enabled"] == true)
        #expect(azure["locales"] as? [String] == ["pt-BR"])
        #expect((azure["phraseList"] as? [String: [String]])?["phrases"] == ["Forgia", "Ana"])
        #expect(gateway["zeroDataRetention"] as? Bool == true)
        #expect(gateway["disallowPromptTraining"] as? Bool == true)
    }

    @Test func maiResponseReadsProviderMetadataAzurePhrases() throws {
        let payload = """
        {
          "text": "Oi tudo bem",
          "providerMetadata": {
            "azure": {
              "phrases": [
                { "offsetMilliseconds": 500, "durationMilliseconds": 1500, "speaker": 0, "text": "Oi" },
                { "offsetMilliseconds": 2200, "durationMilliseconds": 1800, "speaker": 1, "text": "Tudo bem" },
                { "offsetMilliseconds": 10500, "durationMilliseconds": 1500, "speaker": 1, "text": "Ghost" }
              ]
            }
          }
        }
        """.data(using: .utf8)!

        let segs = try MeetingTranscription.segments(from: payload, chunkOffset: 600, chunkDuration: 10.0).get()
        #expect(segs.count == 2)
        #expect(segs[0].start == 600.5)
        #expect(segs[0].speakerID == "speaker_0")
        #expect(segs[1].speakerID == "speaker_1")
    }

    @Test func unlabeledSpeechCannotVerifyAnIdentity() throws {
        let data = Data(#"{"text":"Hello","segments":[{"startSecond":0,"endSecond":2,"text":"Hello"}]}"#.utf8)
        guard case .failure = MeetingTranscription.segments(from: data, requireSpeakers: true) else {
            Issue.record("Unlabeled speech was accepted as diarized")
            return
        }
        #expect(try MeetingTranscription.segments(from: data).get().first?.text == "Hello")
    }

    @Test func oneContinuousPhraseCanSpanBothVoiceClips() {
        let speech = TranscriptSegment(start: 0, end: 10, speakerID: "speaker_0", text: "Hello again")
        #expect(PairwiseVoiceGate.isSameSpeaker(segments: [speech], boundarySeconds: 5))
    }

    @Test func pairwiseVoiceGateMatchesSameDominantSpeakerAcrossBoundary() {
        let same = [
            TranscriptSegment(start: 0.2, end: 6.5, speakerID: "speaker_0", text: "A"),
            TranscriptSegment(start: 8.5, end: 14.0, speakerID: "speaker_0", text: "B"),
        ]
        let diff = [
            TranscriptSegment(start: 0.2, end: 6.5, speakerID: "speaker_0", text: "A"),
            TranscriptSegment(start: 8.5, end: 14.0, speakerID: "speaker_1", text: "B"),
        ]
        #expect(PairwiseVoiceGate.isSameSpeaker(segments: same, boundarySeconds: 7.5))
        #expect(!PairwiseVoiceGate.isSameSpeaker(segments: diff, boundarySeconds: 7.5))
    }

    @Test func digestKeepsCollectingHeadersAfterTextLimitAndViceVersa() {
        let now = Date()
        func frame(_ index: Int, lines: [String]) -> FrameRecord {
            FrameRecord(id: String(index), start: now, end: now, display: 1, focused: true, app: nil,
                        bundleID: nil, windowTitle: "Window \(index)", image: "", text: nil, newLines: lines)
        }
        let lines = (0...60).map { "Line \($0)" }
        let headers = (1...13).map { frame($0, lines: []) }
        let text = frame(1, lines: ["Line 0"] + lines)
        let expected = "Windows on screen:\n" + (1...12).map { "- Window \($0)" }.joined(separator: "\n")
            + "\n\nOn-screen text excerpts:\n" + lines.prefix(60).joined(separator: "\n")
        for frames in [[text] + headers, headers + [text]] {
            #expect(MeetingOCRContext.digest(frames: frames, from: now, to: now) == expected)
        }
    }

    @Test func ocrDigestFiltersTimeRangeSkipsSecretFramesAndRedacts() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let t1 = Date(timeIntervalSince1970: 1_100)
        let frames = [
            FrameRecord(id: "f0", start: Date(timeIntervalSince1970: 500), end: Date(timeIntervalSince1970: 600), display: 0, focused: true, app: "Safari", bundleID: nil, windowTitle: "Old", image: "0.jpg", text: "Outside range", newLines: nil),
            FrameRecord(id: "f1", start: t0, end: t1, display: 0, focused: true, app: "Google Chrome", bundleID: nil, windowTitle: "Meet - Planning", place: "meet.google.com/abc", image: "1.jpg", text: "Ana Silva\nBruno Costa\nToken sk-123456789012345678901234", newLines: nil),
            FrameRecord(id: "f2", start: t0, end: t1, display: 0, focused: true, app: "1Password", bundleID: nil, windowTitle: "Vault", image: "2.jpg", text: "Top Secret", newLines: nil, secretOnScreen: true),
        ]
        let digest = MeetingOCRContext.digest(frames: frames, from: t0, to: t1)
        #expect(digest.contains("Ana Silva"))
        #expect(digest.contains("Bruno Costa"))
        #expect(!digest.contains("Outside range"))
        #expect(!digest.contains("Top Secret"))
        #expect(!digest.contains("sk-123456789012345678901234"))
        #expect(digest.contains(Secrets.placeholder))
    }

    @Test func analysisDecoderUnwrapsCodeFenceAndParsesSchema() throws {
        let reply = """
        {
          "choices": [
            {
              "message": {
                "content": "```json\\n{\\"title\\": \\"Sprint Review\\", \\"tldr\\": \\"Shipped v2.\\", \\"decisions\\": [{\\"text\\": \\"Ship Friday\\", \\"timestampSeconds\\": 42}], \\"actionItems\\": [{\\"ownerSpeakerID\\": \\"speaker_1\\", \\"ownerName\\": \\"Person 1\\", \\"task\\": \\"Send notes\\", \\"due\\": \\"Tomorrow\\", \\"timestampSeconds\\": 80}], \\"topics\\": [{\\"title\\": \\"Launch\\", \\"summary\\": \\"All green.\\", \\"timestampSeconds\\": 10}], \\"openQuestions\\": [\\"Pricing tier?\\"], \\"speakerGuesses\\": [{\\"speakerID\\": \\"speaker_1\\", \\"suggestedName\\": \\"Ana\\", \\"confidence\\": 0.9, \\"reason\\": \\"Called Ana at 00:20\\"}]}\\n```"
              }
            }
          ]
        }
        """.data(using: .utf8)!

        let analysis = try MeetingAnalysisCodec.decode(reply).get()
        #expect(analysis.title == "Sprint Review")
        #expect(analysis.decisions.count == 1)
        #expect(analysis.actionItems.first?.ownerSpeakerID == "speaker_1")
        #expect(analysis.speakerGuesses.first?.suggestedName == "Ana")
        #expect(analysis.openQuestions == ["Pricing tier?"])
    }
}
