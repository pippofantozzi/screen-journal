import Foundation
import Testing
@testable import JournalCore

struct PeopleTests {
    @Test func runningCentroidAveragesAndReNormalizesAcrossMeetings() {
        let v1: [Float] = [1, 0, 0, 0]
        let v2: [Float] = [0, 1, 0, 0]
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 2_000)

        var ana = Person(name: "Ana", embedding: v1, embeddingCount: 1, lastMetAt: t1, meetingCount: 1)
        ana = ana.updatingEmbedding(v2, metAt: t2, incrementMeeting: true)

        #expect(ana.embeddingCount == 2)
        #expect(ana.meetingCount == 2)
        #expect(ana.lastMetAt == t2)
        let expected = Float(1.0 / sqrt(2.0))
        #expect(abs((ana.embedding?[0] ?? 0) - expected) < 0.001)
        #expect(abs((ana.embedding?[1] ?? 0) - expected) < 0.001)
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
        let p1 = Person(name: "Ana", embedding: [1, 0, 0], embeddingCount: 2, lastMetAt: Date(timeIntervalSince1970: 100), meetingCount: 2)
        let p2 = Person(name: "Ana Silva", role: "PM", aliases: ["Aninha"], embedding: [0, 1, 0], embeddingCount: 1, clipFilename: "p2.m4a", lastMetAt: Date(timeIntervalSince1970: 500), meetingCount: 1)
        let merged = PeopleDirectory(people: [p1, p2]).merging(sourceID: p2.id, into: p1.id)

        #expect(merged.people.count == 1)
        let ana = try! #require(merged.person(id: p1.id))
        #expect(ana.aliases.contains("Ana Silva"))
        #expect(ana.aliases.contains("Aninha"))
        #expect(ana.meetingCount == 3)
        #expect(ana.embeddingCount == 3)
        #expect(ana.role == "PM")
        #expect(ana.clipFilename == "p2.m4a")
        #expect(ana.lastMetAt == Date(timeIntervalSince1970: 500))
    }

    @Test func hungarianMatcherSeparatesAutoMatchGrayZoneAndUnknown() {
        let ana = Person(name: "Ana", embedding: [1, 0, 0, 0])
        let bruno = Person(name: "Bruno", embedding: [0, 1, 0, 0])
        let me = Person(name: "Filippo", isMe: true, embedding: [0, 0, 1, 0])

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
