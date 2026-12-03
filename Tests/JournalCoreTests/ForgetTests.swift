import Foundation
import Testing
@testable import JournalCore

/// A frame row with full control over what the forget/tidy plans look at.
func row(_ id: String, at offset: TimeInterval, for duration: TimeInterval = 10, display: Int = 1, focused: Bool = true,
         app: String = "Chrome", title: String? = "Tab", image: String? = nil,
         text: String? = nil, newLines: [String]? = nil, secretOnScreen: Bool? = nil) -> FrameRecord {
    FrameRecord(
        id: id, start: base + offset, end: base + offset + duration, display: display, focused: focused,
        app: app, bundleID: "id.\(app)", windowTitle: title, image: image ?? "frames/\(id).heic",
        text: text, newLines: newLines, secretOnScreen: secretOnScreen
    )
}

struct ForgetPeriodsTests {
    @Test func dropsEveryPeriodAndKeepsWhatLiesBetween() {
        let frames = [row("a", at: 0), row("b", at: 10), row("c", at: 20), row("d", at: 30)]
        let periods = [DateInterval(start: base, end: base + 10), DateInterval(start: base + 20, end: base + 30)]
        let p = Forget.plan(frames: frames, events: [], sessions: [], imagesOnDisk: [], target: .periods(periods))
        #expect(p.frames.map(\.id) == ["b", "d"])
        #expect(p.deleteImages == ["frames/a.heic", "frames/c.heic"])
    }

    @Test func keepsAScreenshotAKeptRowStillShowsAndTheDaysGapMarkers() {
        let frames = [row("a", at: 0), row("b", at: 10, image: "frames/a.heic")]
        let events = [EventRecord(at: base + 5, kind: .appSwitch, app: "YouTube"), EventRecord(at: base + 8, kind: .idle)]
        let p = Forget.plan(frames: frames, events: events, sessions: [], imagesOnDisk: [],
                            target: .periods([DateInterval(start: base, end: base + 10)]))
        #expect(p.frames.map(\.id) == ["b"])
        #expect(p.deleteImages.isEmpty)
        #expect(p.brokenReferences == 0)
        #expect(p.events.map(\.kind) == [.idle])
    }
}

struct ForgetRangeTests {
    let frames = [
        row("a", at: 0, text: "one"),
        row("b", at: 10, newLines: ["two"]),
        row("c", at: 20, newLines: ["three"]),
    ]

    func plan(_ from: TimeInterval, _ to: TimeInterval, events: [EventRecord] = []) -> Forget.Plan {
        Forget.plan(frames: frames, events: events, sessions: [], imagesOnDisk: [], target: .range(from: base + from, to: base + to))
    }

    @Test func isHalfOpen() {
        let events = [EventRecord(at: base + 10, kind: .note, text: "in"), EventRecord(at: base + 20, kind: .note, text: "out")]
        let p = plan(10, 20, events: events)
        #expect(p.frames.map(\.id) == ["a", "c"])
        #expect(p.events.map(\.text) == ["out"])
        #expect(p.deleteImages == ["frames/b.heic"])
    }

    @Test func removesPartlyOverlappingFramesAndReportsTheirFullSpan() {
        let p = plan(15, 25)
        #expect(p.frames.map(\.id) == ["a"])
        #expect(p.removedSpan == DateInterval(start: base + 10, end: base + 30))
    }

    @Test func removesOverlappingSessions() {
        let sessions = SessionBuilder.sessions(from: [frame("x", at: 0, for: 10, app: "Mail"), frame("y", at: 10, for: 10, app: "Excel")])
        let p = Forget.plan(frames: [], events: [], sessions: sessions, imagesOnDisk: [], target: .range(from: base + 10, to: base + 15))
        #expect(p.sessions.map(\.app) == ["Mail"])
        #expect(p.removedSpan == nil)
    }

    @Test func deletesRemovedImageStillUsedByKeptRowAndCountsIt() {
        let frames = [row("a", at: 0, text: "one"), row("b", at: 10, image: "frames/a.heic", newLines: ["two"])]
        let p = Forget.plan(frames: frames, events: [], sessions: [], imagesOnDisk: [], target: .range(from: base, to: base + 10))
        #expect(p.frames.map(\.id) == ["b"])
        #expect(p.deleteImages == ["frames/a.heic"])
        #expect(p.brokenReferences == 1)
    }
}

struct ForgetTermsTests {
    func plan(_ frames: [FrameRecord], _ terms: [String], events: [EventRecord] = [], sessions: [Session] = []) -> Forget.Plan {
        Forget.plan(frames: frames, events: events, sessions: sessions, imagesOnDisk: [], target: .terms(terms))
    }

    @Test func removesTheWholeVisitButNotTheNextWindow() {
        let frames = [
            row("a", at: 0, text: "Invoice 42\nTotal"),
            row("b", at: 10, image: "frames/a.heic", newLines: ["Paid"]),
            row("c", at: 20, image: "frames/a.heic"),
            row("d", at: 30, title: "Other", text: "Nothing here"),
        ]
        let p = plan(frames, ["invoice"])
        #expect(p.frames.map(\.id) == ["d"])
        #expect(p.deleteImages == ["frames/a.heic"])
        #expect(p.brokenReferences == 0)
        #expect(p.removedSpan == DateInterval(start: base, end: base + 30))
    }

    @Test func aMatchLaterInTheVisitRemovesItsStartToo() {
        let frames = [row("a", at: 0, text: "Hello"), row("b", at: 10, newLines: ["Invoice 42"])]
        #expect(plan(frames, ["INVOICE"]).frames.isEmpty)
    }

    @Test func newTextInTheSameWindowStartsANewVisit() {
        let frames = [row("a", at: 0, text: "Hello"), row("b", at: 10, text: "Invoice 42")]
        #expect(plan(frames, ["invoice"]).frames.map(\.id) == ["a"])
    }

    @Test func visitsArePerDisplay() {
        let frames = [
            row("a", at: 0, display: 1, text: "Hello"),
            row("b", at: 0, display: 2, text: "Other"),
            row("c", at: 10, display: 1, newLines: ["Invoice"]),
        ]
        #expect(plan(frames, ["invoice"]).frames.map(\.id) == ["b"])
    }

    @Test func matchesIgnoringCaseAndDiacritics() {
        let frames = [row("a", at: 0, title: "Verificação de conta", text: "x"), row("b", at: 10, title: "Other", text: "y")]
        #expect(plan(frames, ["verificacao"]).frames.map(\.id) == ["b"])
    }

    @Test func matchesAppName() {
        let frames = [row("a", at: 0, app: "WhatsApp", text: "x"), row("b", at: 10, app: "Mail", text: "y")]
        #expect(plan(frames, ["whatsapp"]).frames.map(\.app) == ["Mail"])
    }

    @Test func removesMatchingEvents() {
        let events = [
            EventRecord(at: base, kind: .appSwitch, app: "WhatsApp"),
            EventRecord(at: base, kind: .note, windowTitle: "Bank — Login", text: "ugh"),
            EventRecord(at: base, kind: .note, text: "keep me"),
        ]
        let p = plan([], ["whatsapp", "bank"], events: events)
        #expect(p.events.map(\.text) == ["keep me"])
    }

    @Test func removesSessionsOfRemovedVisitsOnly() {
        let frames = [
            row("a", at: 0, app: "Mail", title: "Inbox", text: "Invoice"),
            row("b", at: 10, app: "Excel", title: "Budget", text: "numbers"),
            row("c", at: 20, display: 2, focused: false, app: "Slack", title: "general", text: "invoice too"),
        ]
        let sessions = SessionBuilder.sessions(from: frames)
        let p = plan(frames, ["invoice"], sessions: sessions)
        #expect(p.frames.map(\.id) == ["b"])
        #expect(p.sessions.map(\.app) == ["Excel"])
    }

    @Test func removesSessionsWhoseTitleWasStabilized() {
        let frames = [row("a", at: 0, title: "(2) Inbox", text: "Invoice")]
        let p = plan(frames, ["invoice"], sessions: SessionBuilder.sessions(from: frames))
        #expect(p.sessions.isEmpty)
    }

    @Test func deletesImagesOnlyRemovedSessionsReferenced() {
        let frames = [row("a", at: 0, text: "Invoice")]
        let orphan = Session(start: base, end: base + 10, app: "Chrome", bundleID: "id.Chrome", windowTitle: "Tab",
                             frames: 1, representativeFrame: "frames/old.heic")
        let p = plan(frames, ["invoice"], sessions: [orphan])
        #expect(p.sessions.isEmpty)
        #expect(p.deleteImages == ["frames/a.heic", "frames/old.heic"])
    }
}

struct ForgetOrphanTests {
    /// Rows named by their local capture time, like real frame ids.
    let frames = [
        row("100000-d1", at: 0, for: 30, text: "Invoice"),
        row("100030-d1", at: 30, for: 30, title: "Other", text: "kept"),
    ]

    func plan(onDisk: [String]) -> Forget.Plan {
        Forget.plan(frames: frames, events: [], sessions: [], imagesOnDisk: onDisk, target: .terms(["invoice"]))
    }

    @Test func deletesUnreferencedImagesTakenDuringARemovedRow() {
        let p = plan(onDisk: ["frames/100000-d1.heic", "frames/100015-d2.heic", "frames/100030-d1.heic"])
        #expect(p.deleteImages == ["frames/100000-d1.heic", "frames/100015-d2.heic"])
    }

    @Test func keepsUnreferencedImagesOutsideRemovedRows() {
        let p = plan(onDisk: ["frames/095959-d1.heic", "frames/100045-d1.heic", "notes.txt"])
        #expect(p.deleteImages == ["frames/100000-d1.heic"])
    }

    @Test func neverDeletesAKeptRowsImageAtTheEdge() {
        // 10:00:30 is the removed row's end and the kept row's own image.
        #expect(!plan(onDisk: ["frames/100030-d1.heic"]).deleteImages.contains("frames/100030-d1.heic"))
    }
}

struct TidyTests {
    let frames = [
        row("a", at: 0, text: "start"),
        row("b", at: 10, newLines: ["more"]),
        row("c", at: 20, newLines: ["even more"]),
        row("x", at: 30, newLines: ["filler"]),
        row("d", at: 40, title: "Other", text: "next window"),
    ]

    var sessions: [Session] {
        [Session(start: base, end: base + 50, app: "Chrome", bundleID: "id.Chrome", windowTitle: "Tab",
                 frames: 5, representativeFrame: "frames/c.heic")]
    }

    let note = EventRecord(at: base + 15, kind: .note, frameID: "b", text: "look")

    let onDisk = ["frames/a.heic", "frames/b.heic", "frames/c.heic", "frames/x.heic", "frames/d.heic", "frames/stray.heic"]

    func slim(_ plan: Tidy.Plan) -> (delete: [String], frames: [FrameRecord])? {
        guard case let .slim(delete, frames) = plan else { Issue.record("expected slim, got \(plan)"); return nil }
        return (delete, frames)
    }

    @Test func keepsVisitStartsRepresentativesAndNotedFrames() {
        let plan = slim(Tidy.plan(frames: frames, sessions: sessions, notes: [note], imagesOnDisk: onDisk))
        #expect(plan?.delete == ["frames/stray.heic", "frames/x.heic"])
    }

    @Test func repointsRowsAtTheLatestKeptImageEarlierInTheirVisit() {
        let plan = slim(Tidy.plan(frames: frames, sessions: sessions, notes: [note], imagesOnDisk: onDisk))
        #expect(plan?.frames.map(\.image) == ["frames/a.heic", "frames/b.heic", "frames/c.heic", "frames/c.heic", "frames/d.heic"])
        #expect(plan?.frames.map(\.id) == frames.map(\.id))
    }

    @Test func noRowReferencesADeletedImage() {
        let shared = [
            row("a", at: 0, text: "start"),
            row("b", at: 10, newLines: ["more"]),
            row("c", at: 20, image: "frames/b.heic", newLines: ["still b"]),
            row("d", at: 30, display: 2, text: "other display"),
            row("e", at: 40, display: 2, newLines: ["more"]),
        ]
        let sessions = [Session(start: base, end: base + 30, app: "Chrome", bundleID: "id.Chrome", windowTitle: "Tab",
                                frames: 3, representativeFrame: "frames/a.heic")]
        let disk = ["frames/a.heic", "frames/b.heic", "frames/d.heic", "frames/e.heic"]
        guard let plan = slim(Tidy.plan(frames: shared, sessions: sessions, notes: [], imagesOnDisk: disk)) else { return }
        #expect(plan.delete == ["frames/b.heic", "frames/e.heic"])
        #expect(plan.frames.allSatisfy { !plan.delete.contains($0.image) })
        #expect(plan.frames.map(\.image) == ["frames/a.heic", "frames/a.heic", "frames/a.heic", "frames/d.heic", "frames/d.heic"])
    }

    @Test func ignoresImagesNotOnDisk() {
        let plan = slim(Tidy.plan(frames: frames, sessions: sessions, notes: [note], imagesOnDisk: ["frames/x.heic"]))
        #expect(plan?.delete == ["frames/x.heic"])
        #expect(plan?.frames == frames.map { $0.id == "x" ? $0.pointing(at: "frames/c.heic") : $0 })
    }

    @Test func refusesWithoutSessions() {
        let plan = Tidy.plan(frames: frames, sessions: [], notes: [], imagesOnDisk: ["frames/x.heic"])
        guard case .refused = plan else { Issue.record("expected refusal, got \(plan)"); return }
    }

    @Test func refusesWithoutFrames() {
        let plan = Tidy.plan(frames: [], sessions: sessions, notes: [], imagesOnDisk: ["frames/x.heic"])
        guard case .refused = plan else { Issue.record("expected refusal, got \(plan)"); return }
    }

    @Test func nothingOnDiskIsNothingToDo() {
        #expect(Tidy.plan(frames: [], sessions: [], notes: [], imagesOnDisk: []) == .slim(delete: [], frames: []))
    }
}
