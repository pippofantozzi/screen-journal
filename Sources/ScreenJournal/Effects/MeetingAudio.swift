import AVFoundation
import Foundation
import JournalCore

struct MeetingAudio {
    enum Channel { case left, right, monoMix }

    let asset: AVURLAsset
    let source: AVAssetTrack
    let isStereo: Bool
    let sampleCount: Int
    static let rate = 16_000

    static func open(_ url: URL) async throws -> Self {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw LabelError(message: "No audio track found.")
        }
        let descriptions = try await track.load(.formatDescriptions)
        let channels = descriptions.first.flatMap {
            CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mChannelsPerFrame
        } ?? 1
        let duration = try await track.load(.timeRange).duration
        guard duration.isNumeric, duration.seconds > 0 else { throw LabelError(message: "Invalid audio duration.") }
        let count = CMTimeConvertScale(duration, timescale: CMTimeScale(rate), method: .default).value
        return Self(asset: asset, source: track, isStereo: channels >= 2, sampleCount: Int(count))
    }

    func track(_ channel: Channel) -> Track { Track(audio: self, channel: channel) }

    struct Track {
        let audio: MeetingAudio
        let channel: Channel
        var sampleRate: Int { MeetingAudio.rate }
        var count: Int { audio.sampleCount }

        func read(seconds: ClosedRange<Double>) throws -> [Float] {
            let first = max(0, Int(seconds.lowerBound * Double(sampleRate)))
            let last = min(count, Int(seconds.upperBound * Double(sampleRate)))
            guard last > first else { return [] }
            return try read(first..<last)
        }

        func encodedChunk(_ range: Range<Int>) throws -> Data? {
            let samples = try read(range)
            guard !MeetingAudioCodec.isSilent(samples[...]) else { return nil }
            return try MeetingAudioCodec.encodeM4A(samples: samples[...])
        }

        func read(_ range: Range<Int>) throws -> [Float] {
            try autoreleasepool { try decode(range) }
        }

        private func decode(_ range: Range<Int>) throws -> [Float] {
            let reader = try AVAssetReader(asset: audio.asset)
            let scale = CMTimeScale(sampleRate)
            reader.timeRange = CMTimeRange(start: CMTime(value: Int64(range.lowerBound), timescale: scale),
                                           duration: CMTime(value: Int64(range.count), timescale: scale))
            let output = AVAssetReaderTrackOutput(track: audio.source, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: audio.isStereo ? 2 : 1,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false,
            ])
            output.alwaysCopiesSampleData = false
            reader.add(output)
            guard reader.startReading() else { throw LabelError(message: "Could not read audio file.") }

            var samples = [Float]()
            // Reuse one allocation size across chunks cut at slightly different pauses.
            let minute = 60 * sampleRate
            let capacity = range.count < minute ? range.count : ((range.count + minute - 1) / minute) * minute
            samples.reserveCapacity(capacity)
            var scratch = [Float]()
            while let buffer = output.copyNextSampleBuffer() {
                guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
                let bytes = CMBlockBufferGetDataLength(block)
                let size = bytes / MemoryLayout<Float>.stride
                if scratch.count < size { scratch = Array(repeating: 0, count: size) }
                guard bytes > 0, bytes % MemoryLayout<Float>.stride == 0,
                      CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: &scratch) == noErr
                else { throw LabelError(message: "Cannot read audio samples.") }
                if !audio.isStereo {
                    samples.append(contentsOf: scratch.prefix(size))
                } else {
                    for i in stride(from: 0, to: size - 1, by: 2) {
                        switch channel {
                        case .left: samples.append(scratch[i])
                        case .right: samples.append(scratch[i + 1])
                        case .monoMix: samples.append(0.5 * (scratch[i] + scratch[i + 1]))
                        }
                    }
                }
            }
            guard reader.status == .completed, !samples.isEmpty else {
                throw LabelError(message: reader.error?.localizedDescription ?? "Audio decoding failed.")
            }
            return samples
        }
    }
}

enum MeetingAudioCodec {
    /// Encodes a mono 16 kHz Float32 `[-1, 1]` buffer into a compact 32 kbps AAC `.m4a` Data payload.
    static func encodeM4A(samples: ArraySlice<Float>, sampleRate: Int = 16_000, bitRate: Int = 32_000) throws -> Data {
        let tempURL = FileManager.default.temporaryDirectory.appending(path: "sj-chunk-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try autoreleasepool { try writeM4A(samples: samples, to: tempURL, sampleRate: sampleRate, bitRate: bitRate) }
        return try Data(contentsOf: tempURL)
    }

    /// Writes a mono 16 kHz Float32 `[-1, 1]` buffer directly to a 32 kbps AAC `.m4a` file.
    static func writeM4A(samples: ArraySlice<Float>, to outputURL: URL, sampleRate: Int = 16_000, bitRate: Int = 32_000) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }

        let file = try AVAudioFile(forWriting: outputURL, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: bitRate,
        ])
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192),
              let destination = buffer.floatChannelData?[0] else {
            throw LabelError(message: "Cannot allocate audio encoder buffer.")
        }
        try samples.withUnsafeBufferPointer { source in
            for offset in stride(from: 0, to: source.count, by: Int(buffer.frameCapacity)) {
                let count = min(Int(buffer.frameCapacity), source.count - offset)
                destination.update(from: source.baseAddress! + offset, count: count)
                buffer.frameLength = AVAudioFrameCount(count)
                try file.write(from: buffer)
            }
        }
    }

    /// Concatenates `[clipA, silence, clipB]` into a 32 kbps M4A for the Gray-Zone Pairwise Voxtral Gate.
    static func buildPairwiseProbeM4A(
        clipA: ArraySlice<Float>,
        clipB: ArraySlice<Float>,
        silenceSeconds: Double = 1.5,
        sampleRate: Int = 16_000
    ) throws -> (data: Data, boundarySeconds: Double) {
        let silence = [Float](repeating: 0, count: Int(silenceSeconds * Double(sampleRate)))
        let combined = Array(clipA) + silence + Array(clipB)
        let boundary = Double(clipA.count) / Double(sampleRate) + silenceSeconds / 2.0
        let data = try encodeM4A(samples: combined[...], sampleRate: sampleRate, bitRate: 32_000)
        return (data, boundary)
    }

    /// Returns true if peak amplitude stays below ~-36 dBFS (muted or silent channel).
    static func isSilent(_ samples: ArraySlice<Float>) -> Bool {
        let floor: Float = 0.015
        return !samples.contains { abs($0) > floor }
    }
}
