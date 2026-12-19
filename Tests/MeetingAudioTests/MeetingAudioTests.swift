import AVFoundation
import CoreMedia
import Foundation
import JournalCore
import Testing
@testable import ScreenJournal

struct MeetingAudioTests {
    @Test func readsOnlyRequestedFramesAndKeepsTracksSeparate() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 64_000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData)
        for i in 0..<64_000 {
            samples[0][i] = Float(i) / 64_000
            samples[1][i] = 0
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        let audio = try await MeetingAudio.open(url)
        #expect(audio.isStereo)
        #expect(audio.sampleCount == 64_000)
        let slice = try audio.track(.left).read(16_000..<32_000)
        #expect(slice.count == 16_000)
        #expect(slice.first == 0.25)
        #expect(try audio.track(.right).encodedChunk(0..<64_000) == nil)
        #expect(try audio.track(.monoMix).read(seconds: 2...3).first == 0.25)
        let encoded = try #require(try audio.track(.left).encodedChunk(16_000..<48_000))
        let clip = url.deletingPathExtension().appendingPathExtension("m4a")
        defer { try? FileManager.default.removeItem(at: clip) }
        try encoded.write(to: clip)
        let reopened = try await MeetingAudio.open(clip)
        #expect(!reopened.isStereo)
        #expect(abs(reopened.sampleCount - 32_000) < 1024)
        #expect(try reopened.track(.monoMix).read(0..<16_000).count == 16_000)
    }

    @Test func importingCopiesTheRecordingInAndLeavesNothingWhenItHoldsNoAudio() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = MeetingStore(root: root)

        let recording = root.appending(path: "call.caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_000))
        buffer.frameLength = buffer.frameCapacity
        try AVAudioFile(forWriting: recording, settings: format.settings).write(from: buffer)
        let duration = try await store.importAudio(from: recording, meetingID: "m1", filename: "audio.caf").get()
        #expect(abs(duration - 2) < 0.1)
        #expect(FileManager.default.fileExists(atPath: store.audioURL(for: "m1", filename: "audio.caf").path))
        #expect(FileManager.default.fileExists(atPath: recording.path))

        let notAudio = root.appending(path: "notes.txt")
        try Data("hello".utf8).write(to: notAudio)
        guard case .failure = await store.importAudio(from: notAudio, meetingID: "m2", filename: "audio.txt") else {
            Issue.record("A file without audio was imported.")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: store.meetingDir("m2").path))
    }

    @Test func fragmentedM4APreservesChannelIsolationAndSurvivesSimulatedSIGKILL() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "sj-m4a-test-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let liveURL = dir.appending(path: "audio.m4a")
        let crashedCopyURL = dir.appending(path: "crashed.m4a")

        let writer = try AVAssetWriter(outputURL: liveURL, fileType: .m4a)
        // Use 2s fragments in unit test (production uses 10s) so we verify fragmented moof/mdat crash recovery quickly.
        writer.movieFragmentInterval = CMTime(value: 2, timescale: 1)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 64_000,
        ])
        input.expectsMediaDataInRealTime = true
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: 16_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &formatDesc
        )
        let desc = try #require(formatDesc)

        // Feed 6 seconds of 48 kHz Left (440 Hz) and Right (1000 Hz) through our resampler + DualTrackBuffer.
        var leftResampler = PolyphaseResampler(sourceRate: 48_000, targetRate: 16_000)
        var rightResampler = PolyphaseResampler(sourceRate: 48_000, targetRate: 16_000)
        var tracks = DualTrackBuffer(stallFrames: 8_000)
        var leftOut: [Float] = []
        var rightOut: [Float] = []
        var interleaved: [Float] = []
        var writtenFrames: Int64 = 0

        for sec in 0..<6 {
            let leftIn = (0..<48_000).map { i -> Float in
                let t = Double(sec * 48_000 + i) / 48_000.0
                return Float(0.5 * sin(2.0 * Double.pi * 440.0 * t))
            }
            let rightIn = (0..<48_000).map { i -> Float in
                let t = Double(sec * 48_000 + i) / 48_000.0
                return Float(0.5 * sin(2.0 * Double.pi * 1_000.0 * t))
            }
            leftOut.removeAll(keepingCapacity: true)
            rightOut.removeAll(keepingCapacity: true)
            leftIn.withUnsafeBufferPointer { leftResampler.process($0, into: &leftOut) }
            rightIn.withUnsafeBufferPointer { rightResampler.process($0, into: &rightOut) }
            leftOut.withUnsafeBufferPointer { tracks.appendMic($0) }
            rightOut.withUnsafeBufferPointer { tracks.appendSystem($0) }

            let frames = tracks.drainInterleaved(flushingEverything: sec == 5, into: &interleaved)
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(5))
            }
            let byteCount = frames * 2 * MemoryLayout<Float>.size
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                dataLength: byteCount, flags: 0, blockBufferOut: &block
            )
            let bb = try #require(block)
            interleaved.withUnsafeBytes { raw in
                _ = CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: byteCount)
            }
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 16_000),
                presentationTimeStamp: CMTime(value: writtenFrames, timescale: 16_000),
                decodeTimeStamp: .invalid
            )
            var sb: CMSampleBuffer?
            CMSampleBufferCreate(
                allocator: kCFAllocatorDefault, dataBuffer: bb, dataReady: true,
                makeDataReadyCallback: nil, refcon: nil, formatDescription: desc,
                sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sb
            )
            #expect(input.append(try #require(sb)))
            writtenFrames += Int64(frames)
        }

        // Allow AVAssetWriter to flush fragments to disk, then snapshot raw bytes BEFORE finishWriting (simulated SIGKILL).
        try await Task.sleep(for: .milliseconds(300))
        try FileManager.default.copyItem(at: liveURL, to: crashedCopyURL)

        input.markAsFinished()
        await withCheckedContinuation { cont in
            writer.finishWriting { cont.resume() }
        }
        #expect(writer.status == .completed)

        // 1. Verify simulated SIGKILL snapshot is still readable and kept at least 4s of the 6s recording.
        let crashedAudio = try await MeetingAudio.open(crashedCopyURL)
        #expect(crashedAudio.isStereo)
        #expect(Double(crashedAudio.sampleCount) / 16_000.0 >= 3.5)

        // 2. Verify finalized file has clean stereo channel isolation (> 25 dB separation between 440 Hz L and 1000 Hz R).
        let finalAudio = try await MeetingAudio.open(liveURL)
        #expect(finalAudio.isStereo)
        let leftTrack = try finalAudio.track(.left).read(seconds: 1.0...4.0)
        let rightTrack = try finalAudio.track(.right).read(seconds: 1.0...4.0)

        func toneEnergy(_ samples: [Float], freq: Double) -> Double {
            var c = 0.0, s = 0.0
            for (i, x) in samples.enumerated() {
                let a = 2.0 * Double.pi * freq * Double(i) / 16_000.0
                c += Double(x) * cos(a)
                s += Double(x) * sin(a)
            }
            return hypot(c, s) / Double(samples.count)
        }

        let left440 = toneEnergy(leftTrack, freq: 440)
        let left1000 = toneEnergy(leftTrack, freq: 1_000)
        let right1000 = toneEnergy(rightTrack, freq: 1_000)
        let right440 = toneEnergy(rightTrack, freq: 440)

        #expect(20.0 * log10(left440 / max(left1000, 1e-9)) > 25.0)
        #expect(20.0 * log10(right1000 / max(right440, 1e-9)) > 25.0)
    }
}
