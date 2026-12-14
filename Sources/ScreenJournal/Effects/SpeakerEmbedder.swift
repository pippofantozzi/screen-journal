import Accelerate
import CoreML
import Foundation
import JournalCore

/// On-device WeSpeaker-ResNet34-LM CoreML speaker embedder running on Apple Neural Engine / GPU / CPU.
/// Zero external package dependencies: the 13.3 MB MIT-licensed float16 `.mlmodelc` ships in the app; dev builds download it on first use.
final class SpeakerEmbedder {

    private static let modelFiles = [
        "coremldata.bin",
        "metadata.json",
        "model.mil",
        "analytics/coremldata.bin",
        "weights/weight.bin",
    ]
    private static let baseRemoteURL = "https://huggingface.co/aufklarer/WeSpeaker-ResNet34-LM-CoreML/resolve/b358f33f9e268a15aaf4aae0d4e747b82a8499e6/wespeaker.mlmodelc/"
    private static let melBuckets = [20, 50, 100, 200, 300, 500, 750, 1000, 1500, 2000]

    private let fbank = KaldiFbank()

    /// Standard cache location: `~/Library/Application Support/ScreenJournal/Models/wespeaker.mlmodelc`.
    static var cacheModelURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support")
        return appSupport.appending(path: "ScreenJournal/Models/wespeaker.mlmodelc")
    }

    private func loadModel() async throws -> MLModel {
        let modelURL = try await ensureModelOnDisk()
        let config = MLModelConfiguration()
        config.computeUnits = .all
        return try MLModel(contentsOf: modelURL, configuration: config)
    }

    private func ensureModelOnDisk() async throws -> URL {
        let fm = FileManager.default
        if let bundled = Bundle.main.resourceURL?.appending(path: "Models/wespeaker.mlmodelc"),
           isCompleteModel(at: bundled) {
            return bundled
        }

        let target = Self.cacheModelURL
        if isCompleteModel(at: target) {
            return target
        }

        let parent = target.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appending(path: "wespeaker.mlmodelc.downloading-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staging) }

        for relative in Self.modelFiles {
            guard let remote = URL(string: Self.baseRemoteURL + relative) else { continue }
            let destination = staging.appending(path: relative)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let (tempURL, response) = try await URLSession.shared.download(from: remote)
            guard let status = (response as? HTTPURLResponse)?.statusCode, status == 200 else {
                throw LabelError(message: "Failed downloading speaker model file \(relative)")
            }
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: tempURL, to: destination)
        }

        if fm.fileExists(atPath: target.path) {
            try fm.removeItem(at: target)
        }
        try fm.moveItem(at: staging, to: target)
        return target
    }

    private func isCompleteModel(at dir: URL) -> Bool {
        let fm = FileManager.default
        return Self.modelFiles.allSatisfy { fm.fileExists(atPath: dir.appending(path: $0).path) }
    }

    /// Computes a 256-dim L2-normalized voice embedding for a normalized `[-1, 1]` 16 kHz mono slice.
    /// Returns `nil` for ultra-short segments (`< 0.45s`) or silence.
    private func embed(_ samples: ArraySlice<Float>, model: MLModel) async throws -> [Float]? {
        // Kaldi fbank expects int16 amplitude scaling ([-32768, 32767]).
        var scaled = [Float](repeating: 0, count: samples.count)
        var scale: Float = 32_768.0
        samples.withUnsafeBufferPointer { buf in
            vDSP_vsmul(buf.baseAddress!, 1, &scale, &scaled, 1, vDSP_Length(samples.count))
        }

        let flat = fbank.compute(scaled)
        let nFrames = flat.count / 80
        guard nFrames >= 5 else { return nil }
        let targetT = Self.melBuckets.first { $0 >= nFrames } ?? Self.melBuckets.last!

        let totalCount = targetT * 80
        var padded = [Float](repeating: 0, count: totalCount)
        let copyCount = min(nFrames, targetT) * 80
        padded.replaceSubrange(0..<copyCount, with: flat.prefix(copyCount))

        let arr = try MLMultiArray(shape: [1, NSNumber(value: targetT), 80], dataType: .float16)
        padded.withUnsafeMutableBufferPointer { srcPtr in
            var srcBuf = vImage_Buffer(
                data: srcPtr.baseAddress!,
                height: 1,
                width: vImagePixelCount(totalCount),
                rowBytes: totalCount * MemoryLayout<Float>.size
            )
            var dstBuf = vImage_Buffer(
                data: arr.dataPointer,
                height: 1,
                width: vImagePixelCount(totalCount),
                rowBytes: totalCount * MemoryLayout<UInt16>.size
            )
            vImageConvert_PlanarFtoPlanar16F(&srcBuf, &dstBuf, 0)
        }

        let provider = try MLDictionaryFeatureProvider(dictionary: ["mel": arr])
        let out = try await model.prediction(from: provider)
        guard let embArr = out.featureValue(for: "embedding")?.multiArrayValue else { return nil }
        var vec = [Float](repeating: 0, count: 256)
        vec.withUnsafeMutableBufferPointer { dstPtr in
            var srcBuf = vImage_Buffer(
                data: embArr.dataPointer,
                height: 1,
                width: 256,
                rowBytes: 256 * MemoryLayout<UInt16>.size
            )
            var dstBuf = vImage_Buffer(
                data: dstPtr.baseAddress!,
                height: 1,
                width: 256,
                rowBytes: 256 * MemoryLayout<Float>.size
            )
            vImageConvert_Planar16FtoPlanarF(&srcBuf, &dstBuf, 0)
        }
        var normSq: Float = 0
        vDSP_svesq(vec, 1, &normSq, 256)
        var norm = sqrtf(normSq) + 1e-9
        vDSP_vsdiv(vec, 1, &norm, &vec, 1, 256)
        return vec
    }

    /// Computes embeddings for every eligible transcript segment. Returns empty if model cannot load (graceful fallback).
    func embedSegments(
        _ segments: [TranscriptSegment],
        chunkIndices: [Int],
        track: MeetingAudio.Track
    ) async -> [MeetingDiarization.TimedEmbedding] {
        guard !segments.isEmpty, let model = try? await loadModel() else { return [] }
        let rate = track.sampleRate
        var window: [Float] = []
        var offset = 0
        var results: [MeetingDiarization.TimedEmbedding] = []
        results.reserveCapacity(segments.count)
        for (idx, seg) in segments.enumerated() {
            var first = max(0, Int(seg.start * Double(rate)))
            var last = min(track.count, Int(seg.end * Double(rate)))
            guard last - first >= Int(0.45 * Double(rate)) else { continue }
            if last - first > 10 * rate {
                first = (first + last) / 2 - 5 * rate
                last = first + 10 * rate
            }
            if first < offset || last > offset + window.count {
                offset = first
                window = (try? track.read(first..<min(track.count, first + 60 * rate))) ?? []
            }
            switch ProcessInfo.processInfo.thermalState {
            case .serious: try? await Task.sleep(for: .milliseconds(100))
            case .critical: try? await Task.sleep(for: .milliseconds(500))
            default: break
            }
            guard last <= offset + window.count,
                  let vec = try? await embed(window[(first - offset)..<(last - offset)], model: model) else { continue }
            let chunkIdx = idx < chunkIndices.count ? chunkIndices[idx] : 0
            results.append(MeetingDiarization.TimedEmbedding(
                segmentIndex: idx,
                chunkIndex: chunkIdx,
                localSpeakerID: seg.speakerID,
                start: seg.start,
                end: seg.end,
                vector: vec
            ))
        }
        return results
    }
}

/// Kaldi-compatible 80-bin log-mel filterbank with Povey window, pre-emphasis (0.97), and utterance CMVN.
private final class KaldiFbank: @unchecked Sendable {
    private let frameLen = 400
    private let frameShift = 160
    private let nFFT = 512
    private let halfN = 257
    private let nMels = 80
    private let log2n: vDSP_Length = 9
    private let win: [Float]
    private let fb: [[Float]]
    private let fftSetup: FFTSetup

    init() {
        var w = [Float](repeating: 0, count: 400)
        for i in 0..<400 {
            w[i] = powf(0.5 - 0.5 * cosf(2 * .pi * Float(i) / 399.0), 0.85)
        }
        win = w

        func hz2mel(_ f: Float) -> Float { 1127 * logf(1 + f / 700) }
        func mel2hz(_ m: Float) -> Float { 700 * (expf(m / 1127) - 1) }
        let lo = hz2mel(20)
        let hi = hz2mel(7600)
        var bins = [Int](repeating: 0, count: 82)
        for i in 0..<82 {
            let m = lo + (hi - lo) * Float(i) / 81.0
            bins[i] = Int(floorf(513.0 * mel2hz(m) / 16000.0))
        }
        var fbank = [[Float]](repeating: [Float](repeating: 0, count: 257), count: 80)
        for m in 0..<80 {
            let l = bins[m], c = bins[m + 1], r = bins[m + 2]
            if c > l { for k in l..<c { fbank[m][k] = Float(k - l) / Float(c - l) } }
            if r > c { for k in c..<r { fbank[m][k] = Float(r - k) / Float(r - c) } }
        }
        fb = fbank
        fftSetup = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2))!
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    func compute(_ samples: [Float]) -> [Float] {
        let x: [Float] = samples.count < frameLen
            ? samples + [Float](repeating: 0, count: frameLen - samples.count)
            : samples
        let numFrames = 1 + (x.count - frameLen) / frameShift
        var flat = [Float](repeating: 0, count: numFrames * nMels)
        var frame = [Float](repeating: 0, count: nFFT)
        var realp = [Float](repeating: 0, count: nFFT / 2)
        var imagp = [Float](repeating: 0, count: nFFT / 2)
        var power = [Float](repeating: 0, count: halfN)

        for f in 0..<numFrames {
            let start = f * frameShift
            var mean: Float = 0
            x.withUnsafeBufferPointer { buf in
                vDSP_meanv(buf.baseAddress! + start, 1, &mean, vDSP_Length(frameLen))
            }
            for i in 0..<frameLen { frame[i] = x[start + i] - mean }
            for i in stride(from: frameLen - 1, through: 1, by: -1) { frame[i] -= 0.97 * frame[i - 1] }
            frame[0] *= 0.03
            vDSP_vmul(frame, 1, win, 1, &frame, 1, vDSP_Length(frameLen))
            for i in frameLen..<nFFT { frame[i] = 0 }

            realp.withUnsafeMutableBufferPointer { rBuf in
                imagp.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    frame.withUnsafeBytes { raw in
                        let cPtr = raw.bindMemory(to: DSPComplex.self).baseAddress!
                        vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(nFFT / 2))
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                    power[0] = (split.realp[0] * split.realp[0]) / 4
                    power[nFFT / 2] = (split.imagp[0] * split.imagp[0]) / 4
                    for k in 1..<(nFFT / 2) {
                        power[k] = (split.realp[k] * split.realp[k] + split.imagp[k] * split.imagp[k]) / 4
                    }
                }
            }
            let base = f * nMels
            for m in 0..<nMels {
                var e: Float = 0
                vDSP_dotpr(power, 1, fb[m], 1, &e, vDSP_Length(halfN))
                flat[base + m] = logf(max(e, 1e-10))
            }
        }
        // Per-utterance cepstral mean normalization (CMVN).
        for m in 0..<nMels {
            var sum: Float = 0
            for f in 0..<numFrames { sum += flat[f * nMels + m] }
            let mean = sum / Float(numFrames)
            for f in 0..<numFrames { flat[f * nMels + m] -= mean }
        }
        return flat
    }
}
