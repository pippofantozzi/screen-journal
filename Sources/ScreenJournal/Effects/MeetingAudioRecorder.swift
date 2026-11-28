import AVFoundation
import CoreMedia
import Foundation
import JournalCore
import os

/// Dual-track streaming meeting recorder: Left = Microphone (You), Right = System Audio (Others).
/// Streams directly to `audio.m4a` (16 kHz stereo AAC @ 64 kbps, ~28 MB/hr) and holds a sleep assertion while active.
final class MeetingAudioRecorder: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    static let sampleRate = 16_000
    private static let log = Logger(subsystem: "com.filippofantozzi.ScreenJournal", category: "meeting-recorder")

    struct Levels: Sendable {
        let mic: Float
        let system: Float
        let elapsedSeconds: TimeInterval
    }

    private let writerQueue = DispatchQueue(label: "com.filippofantozzi.ScreenJournal.meeting-writer")
    private let micQueue = DispatchQueue(label: "com.filippofantozzi.ScreenJournal.meeting-mic")
    private let lock = NSLock()

    private var captureSession: AVCaptureSession?
    private let systemAudio = SystemAudioCapture()
    private let sleepGuard = IOPMAssertionGuard()
    private var assetWriter: AVAssetWriter?
    private var writerInput: AVAssetWriterInput?
    private var formatDesc: CMAudioFormatDescription?
    private var flushTimer: DispatchSourceTimer?

    private var outputURL: URL?
    private var micPending: [Float] = []
    private var sysPending: [Float] = []
    private var writtenFrames: Int64 = 0
    private var paused = false
    private var isStopping = false
    private var hasSystemAudio = false
    private var lastMicLevel: Float = 0
    private var lastSystemLevel: Float = 0
    private var onLevels: @Sendable (Levels) -> Void = { _ in }

    func start(
        to outputURL: URL,
        micDeviceUID: String?,
        excludedBundleIDs: Set<String>,
        onLevels: @escaping @Sendable (Levels) -> Void
    ) async -> Result<Bool, LabelError> {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: outputURL.path) {
                try fm.removeItem(at: outputURL)
            }
        } catch {
            return .failure(LabelError(message: error.localizedDescription))
        }

        guard let device = micDeviceUID.flatMap(AVCaptureDevice.init(uniqueID:)) ?? AVCaptureDevice.default(for: .audio),
              let micInput = try? AVCaptureDeviceInput(device: device)
        else {
            return .failure(LabelError(message: "No microphone."))
        }

        // Configure stereo AVAssetWriter (Left = Mic, Right = System Audio).
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: outputURL, fileType: .m4a)
        } catch {
            return .failure(LabelError(message: error.localizedDescription))
        }
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 64_000,
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: outputSettings)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else {
            return .failure(LabelError(message: "Could not configure meeting audio writer."))
        }
        writer.add(input)
        guard writer.startWriting() else {
            return .failure(LabelError(message: writer.error?.localizedDescription ?? "Failed starting audio writer."))
        }
        writer.startSession(atSourceTime: .zero)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(Self.sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var desc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &desc
        )
        guard let desc else {
            writer.cancelWriting()
            return .failure(LabelError(message: "Could not create stereo format description."))
        }

        // Start microphone capture session (no VPIO — preserves call app's own AEC and Bluetooth profiles).
        let micOutput = AVCaptureAudioDataOutput()
        micOutput.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        micOutput.setSampleBufferDelegate(self, queue: micQueue)
        let session = AVCaptureSession()
        guard session.canAddInput(micInput), session.canAddOutput(micOutput) else {
            writer.cancelWriting()
            return .failure(LabelError(message: "Could not open microphone session."))
        }
        session.addInput(micInput)
        session.addOutput(micOutput)

        lock.withLock {
            self.outputURL = outputURL
            self.assetWriter = writer
            self.writerInput = input
            self.formatDesc = desc
            self.micPending = []
            self.sysPending = []
            self.writtenFrames = 0
            self.paused = false
            self.isStopping = false
            self.lastMicLevel = 0
            self.lastSystemLevel = 0
            self.onLevels = onLevels
        }

        // Start system audio capture (gracefully degrades to mic-only if Screen Recording permission is missing).
        let sysResult = await systemAudio.start(excludingBundleIDs: excludedBundleIDs) { [weak self] samples in
            self?.receiveSystemSamples(samples)
        }
        let sysOK: Bool
        switch sysResult {
        case .success: sysOK = true
        case .failure: sysOK = false
        }
        lock.withLock { self.hasSystemAudio = sysOK }

        session.startRunning()
        self.captureSession = session
        // Prevent idle system sleep while recording a meeting (3.5h bounded kernel assertion).
        sleepGuard.acquire(keepDisplayAwake: false, timeout: 3.5 * 3600)

        // Flush synchronized stereo frames every 100ms (1,600 frames @ 16 kHz).
        let timer = DispatchSource.makeTimerSource(queue: writerQueue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            self?.flushChunk()
        }
        timer.resume()
        self.flushTimer = timer

        Self.log.info("meeting recorder started (stereo, systemAudio=\(sysOK)) -> \(outputURL.lastPathComponent, privacy: .public)")
        return .success(sysOK)
    }

    func pause() {
        lock.withLock { paused = true }
    }

    func resume() {
        lock.withLock { paused = false }
    }

    func stop() async -> Result<(url: URL, durationSeconds: Double), LabelError> {
        flushTimer?.cancel()
        flushTimer = nil
        captureSession?.stopRunning()
        captureSession = nil
        await systemAudio.stop()
        sleepGuard.releaseAll()

        let (writer, input, url, frames): (AVAssetWriter?, AVAssetWriterInput?, URL?, Int64) = lock.withLock {
            isStopping = true
            onLevels = { _ in }
            return (assetWriter, writerInput, outputURL, writtenFrames)
        }

        writerQueue.sync {
            self.flushChunk(forceRemaining: true)
        }

        let finalFrames = lock.withLock { writtenFrames }
        let duration = Double(max(frames, finalFrames)) / Double(Self.sampleRate)

        guard let writer, let input, let url else {
            return .failure(LabelError(message: "Recorder was not active."))
        }
        input.markAsFinished()
        await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume() }
        }
        lock.withLock {
            assetWriter = nil
            writerInput = nil
            formatDesc = nil
            micPending = []
            sysPending = []
        }
        if writer.status != .completed {
            return .failure(LabelError(message: writer.error?.localizedDescription ?? "Failed finalizing meeting audio."))
        }
        return .success((url: url, durationSeconds: duration))
    }

    /// Synchronous finalization for `applicationWillTerminate` so an active recording is cleanly closed on disk.
    func stopSync() -> (url: URL, durationSeconds: Double)? {
        flushTimer?.cancel()
        flushTimer = nil
        captureSession?.stopRunning()
        captureSession = nil
        systemAudio.stopSync()
        sleepGuard.releaseAll()

        let (writer, input, url): (AVAssetWriter?, AVAssetWriterInput?, URL?) = lock.withLock {
            isStopping = true
            onLevels = { _ in }
            return (assetWriter, writerInput, outputURL)
        }
        guard let writer, let input, let url else { return nil }
        writerQueue.sync {
            self.flushChunk(forceRemaining: true)
        }
        let duration = Double(lock.withLock { writtenFrames }) / Double(Self.sampleRate)
        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        _ = sem.wait(timeout: .now() + 3.0)
        lock.withLock {
            assetWriter = nil
            writerInput = nil
            formatDesc = nil
        }
        return (url, duration)
    }

    func cancel() async {
        let url = lock.withLock { outputURL }
        _ = await stop()
        if let url { try? FileManager.default.removeItem(at: url) }
    }

    // MARK: Sample ingestion & stereo mixing

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0 else { return }
        var chunk = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
        let copied = chunk.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
        }
        guard copied == kCMBlockBufferNoErr else { return }
        let level = Self.level(chunk)
        lock.withLock {
            guard !paused, !isStopping else { return }
            lastMicLevel = level
            micPending.append(contentsOf: chunk)
            // Guard against unbounded growth if system clock hiccups.
            if micPending.count > Self.sampleRate * 4 {
                micPending.removeFirst(micPending.count - Self.sampleRate * 2)
            }
        }
    }

    private func receiveSystemSamples(_ chunk: [Float]) {
        let level = Self.level(chunk)
        lock.withLock {
            guard !paused, !isStopping else { return }
            lastSystemLevel = level
            sysPending.append(contentsOf: chunk)
            if sysPending.count > Self.sampleRate * 4 {
                sysPending.removeFirst(sysPending.count - Self.sampleRate * 2)
            }
        }
    }

    private func flushChunk(forceRemaining: Bool = false) {
        let targetFrames = 1_600 // 100 ms @ 16 kHz
        let (left, right, pts, input, desc, levels, callback): ([Float], [Float], Int64, AVAssetWriterInput?, CMAudioFormatDescription?, Levels, @Sendable (Levels) -> Void) = lock.withLock {
            guard let input = writerInput, let desc = formatDesc else {
                return ([], [], 0, nil, nil, Levels(mic: 0, system: 0, elapsedSeconds: 0), { _ in })
            }
            if paused && !forceRemaining {
                return ([], [], 0, nil, nil, Levels(mic: 0, system: 0, elapsedSeconds: Double(writtenFrames) / Double(Self.sampleRate)), onLevels)
            }
            let available = max(micPending.count, sysPending.count)
            let count = forceRemaining ? available : min(targetFrames, available)
            guard count > 0, (forceRemaining || count >= 400) else {
                return ([], [], 0, nil, nil, Levels(mic: lastMicLevel, system: lastSystemLevel, elapsedSeconds: Double(writtenFrames) / Double(Self.sampleRate)), onLevels)
            }

            let lTake = min(count, micPending.count)
            var lSlice = Array(micPending.prefix(lTake))
            micPending.removeFirst(lTake)
            if lSlice.count < count { lSlice.append(contentsOf: repeatElement(0, count: count - lSlice.count)) }

            let rTake = min(count, sysPending.count)
            var rSlice = Array(sysPending.prefix(rTake))
            sysPending.removeFirst(rTake)
            if rSlice.count < count { rSlice.append(contentsOf: repeatElement(0, count: count - rSlice.count)) }

            let startFrame = writtenFrames
            writtenFrames += Int64(count)
            let elapsed = Double(writtenFrames) / Double(Self.sampleRate)
            return (lSlice, rSlice, startFrame, input, desc, Levels(mic: lastMicLevel, system: lastSystemLevel, elapsedSeconds: elapsed), onLevels)
        }

        guard !left.isEmpty, let input, let desc, input.isReadyForMoreMediaData else { return }

        let count = left.count
        var interleaved = [Float](repeating: 0, count: count * 2)
        for i in 0..<count {
            interleaved[i * 2] = left[i]
            interleaved[i * 2 + 1] = right[i]
        }

        let byteCount = interleaved.count * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard let blockBuffer else { return }
        interleaved.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                _ = CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: byteCount)
            }
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(Self.sampleRate)),
            presentationTimeStamp: CMTime(value: CMTimeValue(pts), timescale: CMTimeScale(Self.sampleRate)),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: desc,
            sampleCount: count,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        if let sampleBuffer {
            input.append(sampleBuffer)
        }
        callback(levels)
    }

    private static func level(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let meanSq = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)
        guard meanSq > 1e-10 else { return 0 }
        let db = 10 * log10(meanSq)
        return min(1, max(0, (db + 55) / 40))
    }
}
