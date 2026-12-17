import AVFoundation
import Foundation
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
}
