/// Pairs microphone (left) and system-audio (right) samples into equal-length stereo frames without dropping any.
/// A track that runs ahead waits up to `stallFrames` for the other; beyond that the quiet track is filled with silence.
public struct DualTrackBuffer: Sendable {
    public struct Frames: Equatable, Sendable {
        public let left: [Float]
        public let right: [Float]

        public var isEmpty: Bool { left.isEmpty }

        public var interleaved: [Float] {
            var samples = [Float](repeating: 0, count: left.count * 2)
            for index in left.indices {
                samples[index * 2] = left[index]
                samples[index * 2 + 1] = right[index]
            }
            return samples
        }
    }

    private var mic: [Float] = []
    private var system: [Float] = []
    private let stallFrames: Int

    public init(stallFrames: Int) {
        self.stallFrames = stallFrames
    }

    public var pendingFrames: Int { max(mic.count, system.count) }

    public mutating func appendMic(_ samples: [Float]) {
        mic.append(contentsOf: samples)
    }

    public mutating func appendSystem(_ samples: [Float]) {
        system.append(contentsOf: samples)
    }

    public mutating func drain(flushingEverything: Bool = false) -> Frames {
        let paired = min(mic.count, system.count)
        let lead = pendingFrames - paired
        let count = flushingEverything ? pendingFrames : paired + max(0, lead - stallFrames)
        return Frames(left: Self.take(count, from: &mic), right: Self.take(count, from: &system))
    }

    private static func take(_ count: Int, from track: inout [Float]) -> [Float] {
        let available = min(count, track.count)
        var taken = Array(track.prefix(available))
        track.removeFirst(available)
        taken.append(contentsOf: repeatElement(0, count: count - available))
        return taken
    }
}
