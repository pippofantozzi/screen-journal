import Foundation
import Testing
@testable import JournalCore

struct WhatsAppTests {
    @Test func messageBoundsUseUnfilteredNewestFirstPositions() {
        var bounds = WhatsApp.Bounds()
        #expect(bounds.indices == nil)
        bounds.start(at: 7)
        #expect(bounds.indices == 0...7)
        bounds.end = 3
        #expect(bounds.indices == 3...7)
        bounds.start(at: 3)
        #expect(bounds.indices == 3...3)
        bounds.start(at: 1)
        #expect(bounds.indices == 0...1)
        bounds.end = 2
        #expect(bounds.indices == nil)
    }

    @Test func copiedTextIgnoresFormattingAndDirectionMarks() {
        #expect(WhatsApp.searchText(" \u{200e}Hello\n  there\t👋 ") == "Hello there 👋")
        #expect(WhatsApp.searchText("[12:34, 1/2/26] Ana: Hello", copied: true) == "Hello")
        #expect(WhatsApp.searchText("Food: pizza", copied: true) == "Food: pizza")
    }

    @Test func jumpFindsFirstMessageOnOrAfterDayInNewestFirstChat() {
        let dates = [noon.addingTimeInterval(60), noon, noon.addingTimeInterval(-86400)]
        #expect(WhatsApp.jump(in: dates, since: noon, date: { $0 }) == 1)
        #expect(WhatsApp.jump(in: dates, since: noon.addingTimeInterval(-1), date: { $0 }) == 1)
        #expect(WhatsApp.jump(in: dates, since: noon.addingTimeInterval(100), date: { $0 }) == nil)
    }

    @Test func estimateCountsOnlyDownloadedAttachmentsAndSeparatesAudio() {
        var estimate = WhatsApp.Estimate()
        estimate.include(kind: .audio, bytes: 64)
        estimate.include(kind: .photo, bytes: 100)
        estimate.include(kind: .video, bytes: nil)
        #expect(estimate.files == 1 && estimate.voiceNotes == 1)
        #expect(estimate.bytes == 164 && estimate.missing == 1)
    }

    let utc = TimeZone(identifier: "UTC")!
    let noon = Date(timeIntervalSince1970: 1_793_361_600) // 2026-10-30 12:00:00 UTC

    func chat(_ id: Int64, _ name: String, minutesAgo: Double = 0) -> WhatsApp.Chat {
        WhatsApp.Chat(id: id, name: name, lastMessage: noon.addingTimeInterval(-minutesAgo * 60))
    }

    @Test func theExportShortcutStaysOffUntilTurnedOn() {
        #expect(WhatsApp.Shortcut.default == .off)
    }

    @Test func findsTheOpenChatByName() {
        let chats = [chat(1, "Bru"), chat(2, "Forgia LFG! 🚀")]
        #expect(WhatsApp.chat(named: "Forgia LFG! 🚀", among: chats)?.id == 2)
    }

    @Test func ignoresDirectionMarksAndCase() {
        let chats = [chat(1, "\u{200E}You"), chat(2, "\u{202A}+55 11 91615-4460\u{202C}")]
        #expect(WhatsApp.chat(named: "you", among: chats)?.id == 1)
        #expect(WhatsApp.chat(named: "+55 11 91615-4460", among: chats)?.id == 2)
    }

    @Test func twoChatsWithOneNamePicksTheLatest() {
        let chats = [chat(1, "Ro", minutesAgo: 60), chat(2, "Ro", minutesAgo: 1)]
        #expect(WhatsApp.chat(named: "Ro", among: chats)?.id == 2)
    }

    @Test func noNameOrNoMatchIsNoChat() {
        #expect(WhatsApp.chat(named: nil, among: [chat(1, "Bru")]) == nil)
        #expect(WhatsApp.chat(named: "Bruno", among: [chat(1, "Bru")]) == nil)
    }

    @Test func writesTextLikeWhatsAppsOwnExport() {
        let export = WhatsApp.export([
            WhatsApp.Message(date: noon, from: .member(nil), text: "Oi", media: nil),
            WhatsApp.Message(date: noon.addingTimeInterval(65), from: .you, text: "Tudo bem?\nE aí", media: nil),
        ], chat: "Bru", timeZone: utc)
        #expect(export.transcript == """
        [30/10/2026, 12:00:00] Bru: Oi
        [30/10/2026, 12:01:05] You: Tudo bem?
        E aí

        """)
        #expect(export.files.isEmpty)
        #expect(export.missing == 0)
    }

    @Test func groupMembersSpeakUnderTheirOwnNames() {
        let export = WhatsApp.export([
            WhatsApp.Message(date: noon, from: .member("\u{200E}Ro"), text: "Kkkk", media: nil),
        ], chat: "Forgia & Lyna", timeZone: utc)
        #expect(export.transcript == "[30/10/2026, 12:00:00] Ro: Kkkk\n")
    }

    @Test func attachesDownloadedMediaWithNumberedNames() {
        let export = WhatsApp.export([
            WhatsApp.Message(date: noon, from: .you, text: "look", media: .init(kind: .photo, file: "Media/x/a/b/1.jpg")),
            WhatsApp.Message(date: noon, from: .member(nil), text: nil, media: .init(kind: .audio, file: "Media/x/c/d/2.opus")),
        ], chat: "Bru", timeZone: utc)
        #expect(export.transcript == """
        [30/10/2026, 12:00:00] You: <attached: 00000001-PHOTO-2026-10-30-12-00-00.jpg> look
        [30/10/2026, 12:00:00] Bru: <attached: 00000002-AUDIO-2026-10-30-12-00-00.opus>

        """)
        #expect(export.files == [
            .init(source: "Media/x/a/b/1.jpg", name: "00000001-PHOTO-2026-10-30-12-00-00.jpg"),
            .init(source: "Media/x/c/d/2.opus", name: "00000002-AUDIO-2026-10-30-12-00-00.opus"),
        ])
    }

    @Test func voiceNotesCarryTheirTranscriptInTheChatAndBesideTheAudio() {
        let export = WhatsApp.export([
            WhatsApp.Message(date: noon, from: .member(nil), text: nil, media: .init(kind: .audio, file: "Media/x/c/d/2.opus")),
            WhatsApp.Message(date: noon, from: .you, text: nil, media: .init(kind: .audio, file: "Media/x/e/f/3.opus")),
        ], chat: "Bru", timeZone: utc, transcripts: ["Media/x/c/d/2.opus": "Oi, tudo bem?\nVem amanhã"])
        #expect(export.transcript == """
        [30/10/2026, 12:00:00] Bru: <attached: 00000001-AUDIO-2026-10-30-12-00-00.opus>
        Transcript: Oi, tudo bem?
        Vem amanhã
        [30/10/2026, 12:00:00] You: <attached: 00000002-AUDIO-2026-10-30-12-00-00.opus>

        """)
        #expect(export.transcripts == [.init(name: "00000001-AUDIO-2026-10-30-12-00-00.txt", text: "Oi, tudo bem?\nVem amanhã\n")])
    }

    @Test func onlyDownloadedVoiceNotesAreTranscribed() {
        let messages = [
            WhatsApp.Message(date: noon, from: .you, text: nil, media: .init(kind: .audio, file: "Media/a.opus")),
            WhatsApp.Message(date: noon, from: .you, text: nil, media: .init(kind: .audio, file: nil)),
            WhatsApp.Message(date: noon, from: .you, text: nil, media: .init(kind: .video, file: "Media/b.mp4")),
            WhatsApp.Message(date: noon, from: .you, text: "Oi", media: nil),
        ]
        #expect(WhatsApp.voiceNotes(in: messages) == ["Media/a.opus"])
    }

    @Test func mediaNeverDownloadedIsOmittedAndCounted() {
        let export = WhatsApp.export([
            WhatsApp.Message(date: noon, from: .member(nil), text: nil, media: .init(kind: .video, file: nil)),
        ], chat: "Bru", timeZone: utc)
        #expect(export.transcript == "[30/10/2026, 12:00:00] Bru: video omitted\n")
        #expect(export.files.isEmpty)
        #expect(export.missing == 1)
    }

    @Test func messageTypesThatCarryNoContentAreLeftOut() {
        #expect(WhatsApp.content(ofType: 0) == .text)
        #expect(WhatsApp.content(ofType: 7) == .text)
        #expect(WhatsApp.content(ofType: 1) == .media(.photo))
        #expect(WhatsApp.content(ofType: 3) == .media(.audio))
        #expect(WhatsApp.content(ofType: 6) == nil)
        #expect(WhatsApp.content(ofType: 59) == nil)
        #expect(WhatsApp.exportedTypes.sorted() == [0, 1, 2, 3, 7, 8, 11, 15])
    }

    @Test func archiveIsNamedForTheChatAndMinute() {
        #expect(WhatsApp.archiveName(chat: "Forgia LFG! 🚀", at: noon, timeZone: utc) == "Forgia LFG! 🚀 2026-10-30 12.00")
        #expect(WhatsApp.archiveName(chat: "\u{202A}a/b: c\u{202C}", at: noon, timeZone: utc) == "a-b- c 2026-10-30 12.00")
    }
}
