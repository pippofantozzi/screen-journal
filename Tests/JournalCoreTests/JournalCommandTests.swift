import Foundation
import Testing
@testable import JournalCore

struct JournalCommandTests {
    func launch(_ arguments: String...) -> Launch {
        Launch.parse(["/Applications/ScreenJournal.app/Contents/MacOS/ScreenJournal"] + arguments, timeZone: rome)
    }

    func local(_ text: String) -> Date {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = rome
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f.date(from: text)!
    }

    @Test func polishesAMessageWithItsWords() {
        #expect(launch("polish", "--text", "oi tudo bem", "--word", "Forgia")
            == .command(.polish(text: "oi tudo bem", words: ["Forgia"]), root: nil))
        guard case .invalid = launch("polish"), case .invalid = launch("polish", "--text", "  ") else {
            Issue.record("polish needs a message")
            return
        }
    }

    @Test func routesAwakeSubcommandArgumentsVerbatim() {
        #expect(launch("awake", "start", "2h") == .command(.awake(["start", "2h"]), root: nil))
        #expect(launch("awake", "stop") == .command(.awake(["stop"]), root: nil))
        #expect(launch("awake", "status", "--json") == .command(.awake(["status", "--json"]), root: nil))
        #expect(launch("awake", "backstop") == .command(.awake(["backstop"]), root: nil))
    }

    @Test func parsesMeetingsSubcommands() {
        #expect(launch("meetings", "list") == .command(.meetings(.list), root: nil))
        #expect(launch("meetings", "list", "--root", "/tmp/sj") == .command(.meetings(.list), root: "/tmp/sj"))
        #expect(launch("--root", "/tmp/sj", "meetings", "show", "2026-11-28-1430-sync")
            == .command(.meetings(.show(id: "2026-11-28-1430-sync")), root: "/tmp/sj"))
        #expect(launch("meetings", "process", "--audio", "/tmp/m1.wav", "--mono", "--title", "Weekly Sync", "--language", "english")
            == .command(.meetings(.process(audio: "/tmp/m1.wav", mono: true, title: "Weekly Sync", language: .english)), root: nil))
        #expect(launch("meetings", "assign", "--meeting", "m1", "--speaker", "speaker_1", "--person", "Ana Silva")
            == .command(.meetings(.assign(meetingID: "m1", speakerID: "speaker_1", personName: "Ana Silva")), root: nil))
        guard case .invalid = launch("meetings"),
              case .invalid = launch("meetings", "show"),
              case .invalid = launch("meetings", "process")
        else {
            Issue.record("expected invalid meetings commands to fail")
            return
        }
    }

    @Test func exportsAWhatsAppChat() {
        #expect(launch("whatsapp") == .command(.whatsapp(chat: nil, last: 200, out: nil), root: nil))
        #expect(launch("whatsapp", "--chat", "Bru", "--last", "50", "--out", "/tmp")
            == .command(.whatsapp(chat: "Bru", last: 50, out: "/tmp"), root: nil))
        guard case .invalid = launch("whatsapp", "--last", "0"), case .invalid = launch("whatsapp", "--last", "lots") else {
            Issue.record("--last must be a positive whole number")
            return
        }
    }

    @Test func showsARecordingsNarration() {
        #expect(launch("show", "--audio", "a.wav", "--language", "english", "--word", "Forgia")
            == .command(.show(audio: "a.wav", words: ["Forgia"], language: .english), root: nil))
        guard case .invalid(let message) = launch("show") else { Issue.record("started"); return }
        #expect(message.hasPrefix("show needs --audio with a WAV file."))
    }

    @Test func dictatesARecordingWithItsSelectionAndWords() {
        #expect(launch("dictate", "--audio", "a.wav", "--word", "Forgia", "--selection", "Dear Ana", "--word", "Notion")
            == .command(.dictate(audio: "a.wav", selection: "Dear Ana", words: ["Forgia", "Notion"], language: .portuguese), root: nil))
        #expect(launch("dictate", "--audio", "a.wav", "--language", "automatic")
            == .command(.dictate(audio: "a.wav", selection: nil, words: [], language: .automatic), root: nil))
        guard case .invalid = launch("dictate", "--audio", "a.wav", "--language", "klingon"), case .invalid = launch("dictate") else {
            Issue.record("expected a usage error")
            return
        }
    }

    @Test func noSubcommandStartsTheApp() {
        #expect(launch() == .app)
        #expect(launch("-psn_0_12345") == .app)
        #expect(launch("-NSDocumentRevisionsDebugMode", "YES") == .app)
    }

    @Test func forgetsALocalRangeInMinutesOrSeconds() {
        #expect(launch("forget", "--from", "2026-10-21T18:57", "--to", "2026-10-21T19:00:30")
            == .command(.forget(.range(from: local("2026-10-21T18:57:00"), to: local("2026-10-21T19:00:30")), apply: false), root: nil))
    }

    @Test func rangesMaySpanDays() {
        #expect(launch("forget", "--from", "2026-10-20T23:00", "--to", "2026-10-21T01:00", "--apply")
            == .command(.forget(.range(from: local("2026-10-20T23:00:00"), to: local("2026-10-21T01:00:00")), apply: true), root: nil))
    }

    @Test func termsRepeat() {
        #expect(launch("forget", "--term", "WhatsApp", "--term", "wnatsap", "--apply")
            == .command(.forget(.terms(["WhatsApp", "wnatsap"]), apply: true), root: nil))
    }

    @Test func tidyAndRebuildTakeARoot() {
        #expect(launch("tidy", "--keep-days", "0", "--root", "/tmp/sj") == .command(.tidy(keepDays: 0, apply: false), root: "/tmp/sj"))
        #expect(launch("--root", "/tmp/sj", "rebuild") == .command(.rebuild, root: "/tmp/sj"))
    }

    /// Anything that isn't a command must never start a second recorder.
    @Test func helpAndUnknownWordsNeverStartTheApp() {
        for word in ["--help", "-h", "help"] {
            guard case .help(let usage) = launch(word) else { Issue.record("\(word) started the app"); continue }
            #expect(usage.contains("label"))
        }
        guard case .invalid(let message) = launch("lable", "--day", "2026-10-21") else { Issue.record("started"); return }
        #expect(message.contains("lable"))
    }

    @Test func labelsEveryDayOrOneWithTextUnlessTitlesOnly() {
        #expect(launch("label") == .command(.label(days: .every, again: false, titlesOnly: false, apply: false), root: nil))
        #expect(launch("label", "--day", "2026-10-21", "--titles-only", "--apply")
            == .command(.label(days: .on("2026-10-21"), again: false, titlesOnly: true, apply: true), root: nil))
    }

    @Test func labelsTheLastDaysAgain() {
        #expect(launch("label", "--days", "7", "--again", "--apply")
            == .command(.label(days: .last(7), again: true, titlesOnly: false, apply: true), root: nil))
    }

    @Test func picksTheLatestCapturedDays() {
        let captured = ["2026-10-22", "2026-10-20", "2026-10-21"]
        #expect(DayChoice.last(2).pick(from: captured) == ["2026-10-21", "2026-10-22"])
        #expect(DayChoice.every.pick(from: captured).count == 3)
        #expect(DayChoice.on("2026-10-19").pick(from: captured).isEmpty)
    }

    @Test func keepsWhatTheVisionModelSawAndSaidAsEvalCases() {
        #expect(launch("cases", "--out", "/tmp/cases") == .command(.cases(day: nil, out: "/tmp/cases", apply: false), root: nil))
        #expect(launch("cases", "--day", "2026-10-21", "--out", "/tmp/cases", "--apply")
            == .command(.cases(day: "2026-10-21", out: "/tmp/cases", apply: true), root: nil))
    }

    @Test(arguments: [
        ["cases"],
        ["cases", "--out", "/tmp/cases", "--day", "today"],
        ["label", "--day", "yesterday"],
        ["label", "--day"],
        ["label", "--days", "0"],
        ["label", "--day", "2026-10-21", "--days", "3"],
        ["forget"],
        ["forget", "--from", "2026-10-21T19:00"],
        ["forget", "--from", "2026-10-21T19:00", "--to", "2026-10-21T18:00"],
        ["forget", "--from", "yesterday", "--to", "2026-10-21T18:00"],
        ["forget", "--term", "  "],
        ["forget", "--term", "a", "--from", "2026-10-21T18:00", "--to", "2026-10-21T19:00"],
        ["tidy"],
        ["tidy", "--keep-days", "-1"],
        ["tidy", "--keep-days", "7", "--force"],
        ["rebuild", "--apply"],
        ["rebuild", "--root"],
    ])
    func rejectsWhatItCannotDoSafely(arguments: [String]) {
        guard case .invalid = Launch.parse(["sj"] + arguments, timeZone: rome) else {
            Issue.record("accepted \(arguments)")
            return
        }
    }
}
