import Foundation
import Testing
@testable import JournalCore

struct PeopleTests {
    private static func heard(_ name: String, _ embedding: [Float], isMe: Bool = false, in meetingID: String = "m0") -> Person {
        Person(name: name, isMe: isMe).hearing(embedding, meetingID: meetingID, speakerID: "s1", at: Date(timeIntervalSince1970: 100))
    }

    @Test func voiceCentroidIsTheNormalizedMeanOfEveryMeetingSample() {
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 2_000)

        let ana = Person(name: "Ana")
            .hearing([1, 0, 0, 0], meetingID: "m1", speakerID: "s1", at: t1)
            .hearing([0, 1, 0, 0], meetingID: "m2", speakerID: "s1", at: t2)

        #expect(ana.voiceSamples.count == 2)
        #expect(ana.meetingCount == 2)
        #expect(ana.lastMetAt == t2)
        let expected: Float = 1.0 / sqrt(2.0)
        #expect(abs((ana.embedding?[0] ?? 0) - expected) < 0.001)
        #expect(abs((ana.embedding?[1] ?? 0) - expected) < 0.001)
    }

    @Test func hearingTheSameMeetingSpeakerTwiceReplacesInsteadOfDoubleCounting() {
        let t = Date(timeIntervalSince1970: 1_000)
        let ana = Person(name: "Ana")
            .hearing([1, 0], meetingID: "m1", speakerID: "s1", at: t)
            .hearing([0, 1], meetingID: "m1", speakerID: "s1", at: t)

        #expect(ana.voiceSamples.count == 1)
        #expect(ana.meetingCount == 1)
        #expect(ana.embedding == [0, 1])
    }

    @Test func forgettingAWrongMatchRemovesItsInfluenceCompletely() {
        let t = Date(timeIntervalSince1970: 1_000)
        let ana = Person(name: "Ana")
            .hearing([1, 0], meetingID: "m1", speakerID: "s1", at: t)
            .hearing([0, 1], meetingID: "m2", speakerID: "s3", at: t)
            .forgetting(meetingID: "m2", speakerID: "s3")

        #expect(ana.embedding == [1, 0])
        #expect(ana.meetingCount == 1)
        #expect(ana.forgetting(meetingID: "m9", speakerID: "s1") == ana)
    }

    @Test func correctingASpeakerMovesTheVoiceFromTheWrongPersonToTheRightOne() {
        let t = Date(timeIntervalSince1970: 1_000)
        let ana = Person(name: "Ana").hearing([1, 0], meetingID: "m1", speakerID: "s1", at: t)
        let bruno = Person(name: "Bruno")
        let directory = PeopleDirectory(people: [ana, bruno])

        let corrected = directory.attributing(speakerID: "s1", meetingID: "m1", embedding: [1, 0], at: t, to: bruno.id, insteadOf: ana.id)

        #expect(corrected.person(id: ana.id)?.embedding == nil)
        #expect(corrected.person(id: ana.id)?.meetingCount == 0)
        #expect(corrected.person(id: bruno.id)?.embedding == [1, 0])
        #expect(corrected.attributing(speakerID: "s1", meetingID: "m1", embedding: [1, 0], at: t, to: bruno.id, insteadOf: bruno.id) == corrected)

        let unnamed = corrected.attributing(speakerID: "s1", meetingID: "m1", embedding: [1, 0], at: t, to: nil, insteadOf: bruno.id)
        #expect(unnamed.person(id: bruno.id)?.embedding == nil)
    }

    @Test func voiceSamplesKeepOnlyTheMostRecentMeetings() {
        var ana = Person(name: "Ana")
        for index in 0..<(Person.voiceSampleLimit + 3) {
            ana = ana.hearing([1, 0], meetingID: "m\(index)", speakerID: "s1", at: Date(timeIntervalSince1970: Double(index)))
        }
        #expect(ana.voiceSamples.count == Person.voiceSampleLimit)
        #expect(ana.voiceSamples.contains { $0.meetingID == "m0" } == false)
        #expect(ana.meetingCount == Person.voiceSampleLimit + 3)
    }

    @Test func legacyRunningCentroidDecodesAsOneVoiceSample() throws {
        let legacy = #"{"people":[{"id":"7B0E3A0C-6C0B-4F0B-9B67-0C1B7A1E2D3F","name":"Ana","isMe":false,"aliases":[],"embedding":[0,1],"embeddingCount":4,"meetingCount":4}]}"#
        let ana = try #require(try PeopleDirectory.decode(from: Data(legacy.utf8)).people.first)
        #expect(ana.embedding == [0, 1])
        #expect(ana.meetingCount == 4)
        let roundTripped = try PeopleDirectory.decode(from: PeopleDirectory(people: [ana]).encode())
        #expect(roundTripped.people == [ana])
    }

    @Test func directorySearchPrioritizesPrefixThenRecencyAndSupportsAliases() {
        let older = Person(name: "Bruno Costa", role: "Design", aliases: ["Bru"], lastMetAt: Date(timeIntervalSince1970: 100), meetingCount: 5)
        let newer = Person(name: "Beatriz Lima", lastMetAt: Date(timeIntervalSince1970: 500), meetingCount: 1)
        let middle = Person(name: "Carlos Bru", lastMetAt: Date(timeIntervalSince1970: 900), meetingCount: 2)
        let dir = PeopleDirectory(people: [older, newer, middle])

        #expect(dir.search("bru").map(\.name) == ["Bruno Costa", "Carlos Bru"])
        #expect(dir.search("design").map(\.name) == ["Bruno Costa"])
        #expect(dir.findByNameOrAlias("bru")?.id == older.id)
        #expect(dir.search("").map(\.name) == ["Carlos Bru", "Beatriz Lima", "Bruno Costa"])
    }

    @Test func mergingPeopleCombinesAliasesCountsAndEmbeddings() {
        let p1 = Person(name: "Ana")
            .hearing([1, 0, 0], meetingID: "m1", speakerID: "s1", at: Date(timeIntervalSince1970: 50))
            .hearing([1, 0, 0], meetingID: "m2", speakerID: "s1", at: Date(timeIntervalSince1970: 100))
        let p2 = Person(name: "Ana Silva", role: "PM", aliases: ["Aninha"], clipFilename: "p2.m4a")
            .hearing([0, 1, 0], meetingID: "m3", speakerID: "s2", at: Date(timeIntervalSince1970: 500))
        let merged = PeopleDirectory(people: [p1, p2]).merging(sourceID: p2.id, into: p1.id)

        #expect(merged.people.count == 1)
        let ana = try! #require(merged.person(id: p1.id))
        #expect(ana.aliases.contains("Ana Silva"))
        #expect(ana.aliases.contains("Aninha"))
        #expect(ana.meetingCount == 3)
        #expect(ana.voiceSamples.count == 3)
        #expect(ana.role == "PM")
        #expect(ana.clipFilename == "p2.m4a")
        #expect(ana.lastMetAt == Date(timeIntervalSince1970: 500))
    }

    @Test func hungarianMatcherSeparatesAutoMatchGrayZoneAndUnknown() {
        let ana = Self.heard("Ana", [1, 0, 0, 0])
        let bruno = Self.heard("Bruno", [0, 1, 0, 0])
        let me = Self.heard("Filippo", [0, 0, 1, 0], isMe: true)

        let speakers: [(id: String, embedding: [Float])] = [
            ("speaker_1", VoiceMath.l2Normalize([0.98, 0.05, 0, 0])),      // clean match to Ana (~0.998)
            ("speaker_2", VoiceMath.l2Normalize([0.05, 0.70, 0.71, 0])),   // gray zone to Bruno (~0.70)
            ("speaker_3", VoiceMath.l2Normalize([0, 0, 0, 1])),            // complete stranger (0.0)
        ]

        let decisions = PeopleMatcher.match(speakers: speakers, against: [ana, bruno, me])

        if case .autoMatch(let id, let score, _) = decisions["speaker_1"] {
            #expect(id == ana.id)
            #expect(score > 0.95)
        } else {
            Issue.record("expected speaker_1 autoMatch, got \(String(describing: decisions["speaker_1"]))")
        }

        if case .grayZone(let id, let score, _) = decisions["speaker_2"] {
            #expect(id == bruno.id)
            #expect(score >= PeopleMatcher.grayZoneThreshold && score < PeopleMatcher.autoMatchThreshold)
        } else {
            Issue.record("expected speaker_2 grayZone, got \(String(describing: decisions["speaker_2"]))")
        }

        if case .unknown(let best) = decisions["speaker_3"] {
            #expect(best < 0.1)
        } else {
            Issue.record("expected speaker_3 unknown, got \(String(describing: decisions["speaker_3"]))")
        }
    }

    @Test func contextBiasPrioritizesRecentPeopleAndDeduplicates() {
        let p1 = Person(name: "Filippo", aliases: ["Fili"], lastMetAt: Date(timeIntervalSince1970: 200))
        let p2 = Person(name: "Ana", lastMetAt: Date(timeIntervalSince1970: 100))
        let words = MeetingContextBias.words(
            people: [p2, p1],
            dictationWords: ["Forgia", "filippo", "Voxtral"],
            windowTitle: "Meet - Sprint Planning",
            limit: 10
        )
        #expect(words.prefix(5) == ["Filippo", "Fili", "Ana", "Forgia", "Voxtral"])
        #expect(words.contains("Sprint"))
    }
}
