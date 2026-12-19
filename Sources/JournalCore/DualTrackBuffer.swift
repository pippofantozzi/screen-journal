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

    private struct Queue: Sendable {
        private var storage: [Float] = []
        private var head: Int = 0

        var count: Int { storage.count - head }

        mutating func append(_ samples: [Float]) {
            guard !samples.isEmpty else { return }
            storage.append(contentsOf: samples)
        }

        mutating func append(_ samples: UnsafeBufferPointer<Float>) {
            guard !samples.isEmpty else { return }
            storage.append(contentsOf: samples)
        }

        mutating func take(_ requested: Int) -> [Float] {
            let available = min(requested, count)
            var taken = [Float](repeating: 0, count: requested)
            if available > 0 {
                for i in 0..<available {
                    taken[i] = storage[head + i]
                }
                head += available
                compactIfNeeded()
            }
            return taken
        }

        /// Copies `requested` samples (zero-padded if short) into `destination` at stride 2 (channel 0 or 1).
        mutating func drainInterleaved(
            count requested: Int,
            into destination: UnsafeMutablePointer<Float>,
            channelOffset: Int
        ) {
            let available = min(requested, count)
            if available > 0 {
                storage.withUnsafeBufferPointer { buf in
                    let src = buf.baseAddress!.advanced(by: head)
                    for i in 0..<available {
                        destination[i * 2 + channelOffset] = src[i]
                    }
                }
                head += available
                compactIfNeeded()
            }
            if available < requested {
                for i in available..<requested {
                    destination[i * 2 + channelOffset] = 0
                }
            }
        }

        private mutating func compactIfNeeded() {
            if head == storage.count {
                storage.removeAll(keepingCapacity: true)
                head = 0
            } else if head >= 16_384 && head * 2 >= storage.count {
                let remaining = storage.count - head
                storage.withUnsafeMutableBufferPointer { buf in
                    let base = buf.baseAddress!
                    base.update(from: base.advanced(by: head), count: remaining)
                }
                storage.removeLast(head)
                head = 0
            }
        }
    }

    private var mic = Queue()
    private var system = Queue()
    private let stallFrames: Int

    public init(stallFrames: Int) {
        self.stallFrames = stallFrames
    }

    public var pendingFrames: Int { max(mic.count, system.count) }

    public mutating func appendMic(_ samples: [Float]) {
        mic.append(samples)
    }

    public mutating func appendSystem(_ samples: [Float]) {
        system.append(samples)
    }

    public mutating func appendMic(_ samples: UnsafeBufferPointer<Float>) {
        mic.append(samples)
    }

    public mutating func appendSystem(_ samples: UnsafeBufferPointer<Float>) {
        system.append(samples)
    }

    public mutating func drain(flushingEverything: Bool = false) -> Frames {
        let count = drainCount(flushingEverything: flushingEverything)
        guard count > 0 else { return Frames(left: [], right: []) }
        return Frames(left: mic.take(count), right: system.take(count))
    }

    /// Zero-allocation drain that writes paired stereo interleaved frames directly into `interleaved`.
    /// Returns the number of stereo frames written (`interleaved.count == returnedFrames * 2`).
    public mutating func drainInterleaved(
        flushingEverything: Bool = false,
        into interleaved: inout [Float]
    ) -> Int {
        let count = drainCount(flushingEverything: flushingEverything)
        interleaved.removeAll(keepingCapacity: true)
        guard count > 0 else { return 0 }
        let totalFloats = count * 2
        if interleaved.capacity < totalFloats {
            interleaved.reserveCapacity(totalFloats)
        }
        interleaved.append(contentsOf: repeatElement(0, count: totalFloats))
        interleaved.withUnsafeMutableBufferPointer { buf in
            let ptr = buf.baseAddress!
            mic.drainInterleaved(count: count, into: ptr, channelOffset: 0)
            system.drainInterleaved(count: count, into: ptr, channelOffset: 1)
        }
        return count
    }

    private func drainCount(flushingEverything: Bool) -> Int {
        let paired = min(mic.count, system.count)
        let lead = pendingFrames - paired
        return flushingEverything ? pendingFrames : paired + max(0, lead - stallFrames)
    }
}
