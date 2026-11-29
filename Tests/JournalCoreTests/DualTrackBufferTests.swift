import Testing
@testable import JournalCore

struct DualTrackBufferTests {
    @Test func drainsEveryFrameBothTracksHaveAndKeepsTheLeadWaiting() {
        var buffer = DualTrackBuffer(stallFrames: 100)
        buffer.appendMic([1, 1, 1, 1, 1])
        buffer.appendSystem([2, 2, 2])

        let frames = buffer.drain()

        #expect(frames.left == [1, 1, 1])
        #expect(frames.right == [2, 2, 2])
        #expect(buffer.pendingFrames == 2)
    }

    @Test func aLateTickWritesTheWholeBacklogAtOnce() {
        var buffer = DualTrackBuffer(stallFrames: 100)
        buffer.appendMic([Float](repeating: 1, count: 48_000))
        buffer.appendSystem([Float](repeating: 2, count: 48_000))

        #expect(buffer.drain().left.count == 48_000)
        #expect(buffer.pendingFrames == 0)
    }

    @Test func aStalledTrackIsFilledWithSilenceOnlyBeyondTheAllowance() {
        var buffer = DualTrackBuffer(stallFrames: 4)
        buffer.appendMic([1, 1, 1, 1, 1, 1])

        let frames = buffer.drain()

        #expect(frames.left == [1, 1])
        #expect(frames.right == [0, 0])
        #expect(buffer.pendingFrames == 4)
    }

    @Test func flushingEverythingPadsTheShorterTrack() {
        var buffer = DualTrackBuffer(stallFrames: 100)
        buffer.appendMic([1])
        buffer.appendSystem([2, 2, 2])

        let frames = buffer.drain(flushingEverything: true)

        #expect(frames.left == [1, 0, 0])
        #expect(frames.right == [2, 2, 2])
        #expect(buffer.pendingFrames == 0)
    }

    @Test func noSampleIsEverDropped() {
        var buffer = DualTrackBuffer(stallFrames: 8)
        var written = 0
        for burst in [3, 50, 1, 0, 200, 7] {
            buffer.appendMic([Float](repeating: 1, count: burst))
            written += buffer.drain().left.filter { $0 == 1 }.count
        }
        written += buffer.drain(flushingEverything: true).left.filter { $0 == 1 }.count
        #expect(written == 261)
    }

    @Test func interleavesLeftAndRight() {
        let frames = DualTrackBuffer.Frames(left: [1, 2], right: [3, 4])
        #expect(frames.interleaved == [1, 3, 2, 4])
    }
}
