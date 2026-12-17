import CoreGraphics
import Foundation
import Testing
@testable import JournalCore

private func window(_ app: String, _ bounds: CGRect, layer: Int = 0) -> WindowInfo {
    WindowInfo(app: app, bundleID: "test.\(app)", title: nil, bounds: bounds, layer: layer)
}

private func record(frames: [Show.Frame], narration: [TranscriptSegment]?) -> Show.Record {
    Show.Record(id: "s", startedAt: Date(timeIntervalSince1970: 0), duration: 42, app: "Chrome", window: "Settings",
                place: "localhost:3000/settings", frames: frames, narration: narration)
}

private func said(_ start: Double, _ text: String) -> TranscriptSegment {
    TranscriptSegment(start: start, end: start + 2, speakerID: "me", text: text)
}

struct ShowMarkTests {
    @Test func aPressThatBarelyMovesIsAPin() {
        #expect(Show.Mark(points: [CGPoint(x: 10, y: 10), CGPoint(x: 12, y: 11)]).isPin)
        #expect(!Show.Mark(points: [CGPoint(x: 10, y: 10), CGPoint(x: 80, y: 11)]).isPin)
    }

    @Test func boundsHoldEveryPoint() {
        let mark = Show.Mark(points: [CGPoint(x: 10, y: 40), CGPoint(x: 50, y: 20)])
        #expect(mark.bounds == CGRect(x: 10, y: 20, width: 40, height: 20))
    }
}

struct ShowCropTests {
    let display = CGRect(x: 0, y: 0, width: 1000, height: 800)

    @Test func aFrameShowsTheFrontWindowUnderTheMarks() {
        let windows = [window("Front", CGRect(x: 100, y: 100, width: 400, height: 300)), window("Back", display)]
        let crop = Show.crop(around: CGRect(x: 200, y: 200, width: 50, height: 20), windows: windows, display: display, ownBundleID: nil)
        #expect(crop == CGRect(x: 100, y: 100, width: 400, height: 300))
    }

    @Test func marksLeavingTheWindowStretchTheFrame() {
        let windows = [window("Front", CGRect(x: 100, y: 100, width: 400, height: 300))]
        let crop = Show.crop(around: CGRect(x: 300, y: 300, width: 300, height: 20), windows: windows, display: display, ownBundleID: nil)
        #expect(crop.maxX == 624)
        #expect(crop.minX == 100)
    }

    @Test func marksOnNoWindowShowTheWholeDisplay() {
        let windows = [window("Front", CGRect(x: 100, y: 100, width: 400, height: 300))]
        #expect(Show.crop(around: CGRect(x: 800, y: 700, width: 10, height: 10), windows: windows, display: display, ownBundleID: nil) == display)
    }

    @Test func withoutMarksTheFrontWindowIsShown() {
        let windows = [window("Menu", CGRect(x: 0, y: 0, width: 200, height: 200), layer: 25), window("Front", CGRect(x: 100, y: 100, width: 400, height: 300))]
        #expect(Show.crop(around: nil, windows: windows, display: display, ownBundleID: nil) == CGRect(x: 100, y: 100, width: 400, height: 300))
    }
}

struct ShowMarkedTextTests {
    @Test func onlyLinesUnderAMarkAreKeptOnce() {
        let crop = CGRect(x: 100, y: 100, width: 400, height: 200)
        let lines = [
            TextLine(text: "Save changes", minX: 0.4, maxX: 0.6, top: 0.45, height: 0.1),
            TextLine(text: "Far away", minX: 0.0, maxX: 0.1, top: 0.0, height: 0.05),
        ]
        let circle = Show.Mark(points: [CGPoint(x: 260, y: 185), CGPoint(x: 340, y: 215)])
        #expect(Show.markedText(lines, by: [circle, circle], in: crop) == ["Save changes"])
    }
}

struct ShowPromptTests {
    @Test func aFrameFollowsTheSentenceItWasMadeIn() {
        let frames = [
            Show.Frame(index: 1, time: 5, file: "1.jpg", marked: ["Save changes"]),
            Show.Frame(index: 2, time: 30, file: "2.jpg", marked: []),
        ]
        let prompt = Show.prompt(record(frames: frames, narration: [said(0, "This page."), said(4, "This button is off."), said(9, "And then here.")]), folder: "/shows/s")
        let body = prompt.components(separatedBy: "\n").dropFirst(3)
        #expect(Array(body) == [
            "0:00 This page.",
            "0:04 This button is off.",
            "[Frame 1] /shows/s/1.jpg — marked: \"Save changes\"",
            "0:09 And then here.",
            "[Frame 2] /shows/s/2.jpg",
        ])
    }

    @Test func aFrameMadeBeforeTheFirstWordsStillFollowsThem() {
        let prompt = Show.prompt(record(frames: [Show.Frame(index: 1, time: 0.5, file: "1.jpg", marked: [])], narration: [said(2, "Look here.")]), folder: "/f")
        #expect(prompt.hasSuffix("0:02 Look here.\n[Frame 1] /f/1.jpg"))
    }

    @Test func theHeaderSaysWhatItWasAbout() {
        let prompt = Show.prompt(record(frames: [], narration: nil), folder: "/f")
        #expect(prompt.hasPrefix("Show & Tell · 0:42 · Chrome — Settings · localhost:3000/settings\n"))
    }

    @Test func framesAloneStillMakeAPrompt() {
        let prompt = Show.prompt(record(frames: [Show.Frame(index: 1, time: 3, file: "1.jpg", marked: [])], narration: nil), folder: "/f")
        #expect(prompt.hasSuffix("\n[Frame 1] /f/1.jpg"))
    }
}

struct ShowSentencesTests {
    @Test func aSegmentOfSeveralSentencesIsSplitAndTimedByLength() {
        let split = Show.sentences([TranscriptSegment(start: 10, end: 20, speakerID: "me", text: "One two. Three four.")])
        #expect(split.map(\.text) == ["One two.", "Three four."])
        #expect(split[0].start == 10)
        #expect(abs(split[1].start - 14.5) < 0.01)
        #expect(split[1].end == 20)
    }

    @Test func aSingleSentenceIsLeftAlone() {
        let segment = said(3, "Just this one.")
        #expect(Show.sentences([segment]) == [segment])
    }
}
