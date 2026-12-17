import CoreGraphics
import Foundation

/// Show & Tell: she talks while marking the screen. Each mark becomes a screenshot with the mark drawn on it,
/// and her words are laid out around the frames as a prompt a coding agent can read.
public enum Show {
    /// Marks made this close together are one gesture (an arrow in two strokes, two things circled) and share a frame.
    public static let markGap: TimeInterval = 1.2

    /// One ⇧-drag or ⇧-click, in global display points with the origin at the top left, as the window server measures.
    public struct Mark: Equatable, Sendable {
        /// A press that travels less than this is a pin on one spot, not a line.
        public static let pinTravel: CGFloat = 6

        public let points: [CGPoint]

        public init(points: [CGPoint]) {
            self.points = points
        }

        public var bounds: CGRect {
            guard let first = points.first else { return .null }
            return points.dropFirst().reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
        }

        public var isPin: Bool { bounds.width <= Self.pinTravel && bounds.height <= Self.pinTravel }

        /// Where the text she means sits: around a pin, inside a circle, on top of an underline.
        public var area: CGRect { isPin ? bounds.insetBy(dx: -40, dy: -14) : bounds.insetBy(dx: -8, dy: -12) }
    }

    public struct Frame: Codable, Equatable, Sendable {
        /// From 1, in the order she made them.
        public let index: Int
        /// Seconds into what she said.
        public let time: Double
        public let file: String
        /// Text on screen under her marks.
        public let marked: [String]

        public init(index: Int, time: Double, file: String, marked: [String]) {
            self.index = index
            self.time = time
            self.file = file
            self.marked = marked
        }
    }

    public struct Record: Codable, Equatable, Identifiable, Sendable {
        /// Its folder's name.
        public let id: String
        public let startedAt: Date
        public let duration: Double
        public let app: String?
        public let window: String?
        /// The page or folder in front when she started.
        public let place: String?
        public var frames: [Frame]
        /// nil until her words are transcribed; empty when she said nothing.
        public var narration: [TranscriptSegment]?

        public init(id: String, startedAt: Date, duration: Double, app: String?, window: String?, place: String?, frames: [Frame], narration: [TranscriptSegment]?) {
            self.id = id
            self.startedAt = startedAt
            self.duration = duration
            self.app = app
            self.window = window
            self.place = place
            self.frames = frames
            self.narration = narration
        }

        /// The app and window it was about, e.g. `Google Chrome — Settings`.
        public var title: String {
            [app, window].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " — ")
        }
    }

    /// What a frame shows of `display`: the frontmost window under her marks, stretched to hold marks that leave it.
    /// With no marks, the frontmost window; the whole display when no window fits.
    public static func crop(around marks: CGRect?, windows: [WindowInfo], display: CGRect, ownBundleID: String?) -> CGRect {
        guard let marks, !marks.isNull else {
            return WindowPlacement.topWindow(on: display, among: windows, ownBundleID: ownBundleID)?.bounds.intersection(display) ?? display
        }
        let center = CGPoint(x: marks.midX, y: marks.midY)
        let window = windows.first { w in
            w.layer == 0 && w.bounds.width >= 80 && w.bounds.height >= 80 && w.bounds.contains(center)
                && !SystemApps.isIgnored(app: w.app, bundleID: w.bundleID, ownBundleID: ownBundleID)
        }
        guard let window else { return display }
        return window.bounds.union(marks.insetBy(dx: -24, dy: -24)).intersection(display)
    }

    /// The text recognized on a frame showing `crop` that her marks touch, in reading order, each line once.
    public static func markedText(_ lines: [TextLine], by marks: [Mark], in crop: CGRect, limit: Int = 6) -> [String] {
        var seen = Set<String>()
        return lines
            .filter { line in marks.contains { !WindowPlacement.lines([line], inside: $0.area, on: crop).isEmpty } }
            .map { String($0.text.trimmingCharacters(in: .whitespaces).prefix(80)) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .prefix(limit)
            .map { $0 }
    }

    /// Sentence by sentence, so a frame can sit between two of them: a segment holding several is split,
    /// each timed by how far into the segment's text it starts.
    public static func sentences(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        segments.flatMap { segment -> [TranscriptSegment] in
            let text = segment.text
            var starts: [(offset: Int, text: String)] = []
            text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sentence, range, _, _ in
                let trimmed = sentence?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !trimmed.isEmpty { starts.append((text.distance(from: text.startIndex, to: range.lowerBound), trimmed)) }
            }
            guard starts.count > 1 else { return [segment] }
            let perCharacter = (segment.end - segment.start) / Double(max(1, text.count))
            return starts.enumerated().map { index, sentence in
                TranscriptSegment(
                    start: segment.start + Double(sentence.offset) * perCharacter,
                    end: index + 1 < starts.count ? segment.start + Double(starts[index + 1].offset) * perCharacter : segment.end,
                    speakerID: segment.speakerID, text: sentence.text
                )
            }
        }
    }

    /// What lands on the clipboard: her words in order, each frame where she made it, as files an agent can open.
    public static func prompt(_ record: Record, folder: String) -> String {
        let context = [record.title, record.place ?? ""].filter { !$0.isEmpty }
        var lines = [
            (["Show & Tell", DictationClock.format(record.duration)] + context).joined(separator: " · "),
            "I talked while marking my screen. Each frame is a screenshot from that moment, with anything I marked drawn in red. Open every frame where it appears in what I said.",
            "",
        ]
        var waiting = record.frames.sorted { $0.time < $1.time }[...]
        func frames(before time: Double) -> [String] {
            let due = waiting.prefix { $0.time < time }
            waiting = waiting.dropFirst(due.count)
            return due.map { frame in
                let marked = frame.marked.isEmpty ? "" : " — marked: " + frame.marked.map { "\"\($0)\"" }.joined(separator: ", ")
                return "[Frame \(frame.index)] \(folder)/\(frame.file)\(marked)"
            }
        }
        let spoken = (record.narration ?? []).filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        for (index, segment) in spoken.enumerated() {
            // A frame belongs after the sentence she was in when she made it.
            if index > 0 { lines += frames(before: segment.start) }
            lines.append("\(DictationClock.format(segment.start)) \(segment.text.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        lines += frames(before: .infinity)
        return lines.joined(separator: "\n")
    }
}
