import AVFoundation
import CoreAudio
import CoreMedia
import Foundation
import JournalCore
import os

/// Dual-track streaming meeting recorder: Left = Microphone (You), Right = System Audio (Others).
/// Streams directly to `audio.m4a` (16 kHz stereo AAC @ 64 kbps, ~28 MB/hr) in 10-second fragments,
/// so a crash keeps all but the last few seconds.
///
/// Uses direct Core Audio HAL I/O (`AudioDeviceCreateIOProcIDWithBlock`) for the mic and a macOS 14.2+
/// Core Audio Process Tap for system audio — eliminating `AVCaptureSession`/`CMIOGraph` and
/// `ScreenCaptureKit`/`replayd`, with zero steady-state allocations on audio callbacks and a 1 Hz
/// coalesced writer loop.
final class MeetingAudioRecorder: @unchecked Sendable {
    static let sampleRate = 16_000
    private static let log = Logger(subsystem: "com.filippofantozzi.ScreenJournal", category: "meeting-recorder")
    private static let fragmentSeconds: Int64 = 10
    private static let flushIntervalMs = 1000
    private static let flushLeewayMs = 250
    private static let stallFrames = sampleRate / 2
    /// Preallocated ring capacity (~2.73s at 48 kHz = 512 KB per ring).
    private static let ringCapacity = 131_072

    struct Levels: Sendable {
        let mic: Float
        let system: Float
        let elapsedSeconds: TimeInterval
    }

    private let writerQueue = DispatchQueue(label: "com.filippofantozzi.ScreenJournal.meeting-writer", qos: .utility)
    private let deviceListenerQueue = DispatchQueue(label: "com.filippofantozzi.ScreenJournal.meeting-mic-events", qos: .utility)
    private let lock = NSLock()

    // Lock-free / zero-alloc real-time audio rings
    private let micRing = AudioRingBuffer(minimumCapacity: ringCapacity, initialSampleRate: 48_000)
    private let systemRing = AudioRingBuffer(minimumCapacity: ringCapacity, initialSampleRate: 48_000)

    // Core Audio HAL microphone state (no AVCaptureSession, no VPIO)
    private var requestedMicUID: String?
    private var micDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var micIOProcID: AudioDeviceIOProcID?
    private var micIOContext: SystemAudioCapture.RealtimeIOContext?
    private var defaultInputListener: AudioObjectPropertyListenerBlock?
    private var micFormatListener: AudioObjectPropertyListenerBlock?
    private var micAliveListener: AudioObjectPropertyListenerBlock?

    private let systemAudio = SystemAudioCapture()
    private let sleepGuard = IOPMAssertionGuard()
    private var assetWriter: AVAssetWriter?
    private var writerInput: AVAssetWriterInput?
    private var formatDesc: CMAudioFormatDescription?
    private var flushTimer: DispatchSourceTimer?

    // Writer-thread-only preallocated DSP & scratch state (zero steady-state allocations)
    private var tracks = DualTrackBuffer(stallFrames: stallFrames)
    private var micResampler = PolyphaseResampler(sourceRate: 48_000, targetRate: Double(sampleRate))
    private var systemResampler = PolyphaseResampler(sourceRate: 48_000, targetRate: Double(sampleRate))
    private var micDrift = ClockDriftTracker(targetRate: Double(sampleRate))
    private var systemDrift = ClockDriftTracker(targetRate: Double(sampleRate))
    private var drainScratch = [Float](repeating: 0, count: ringCapacity)
    private var micResampledScratch: [Float] = []
    private var systemResampledScratch: [Float] = []
    private var interleavedScratch: [Float] = []

    private var outputURL: URL?
    private var writtenFrames: Int64 = 0
    private var paused = false
    private var isStopping = false
    private var lastMicLevel: Float = 0
    private var lastSystemLevel: Float = 0
    private var onLevels: @Sendable (Levels) -> Void = { _ in }

    deinit {
        flushTimer?.cancel()
        removeDefaultInputWatcher()
        detachMicDevice()
        systemAudio.stopSync()
        sleepGuard.releaseAll()
    }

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

        guard let micID = Self.resolveInputDevice(uid: micDeviceUID) else {
            return .failure(LabelError(message: "No microphone."))
        }

        // Configure stereo AVAssetWriter (Left = Mic, Right = System Audio).
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: outputURL, fileType: .m4a)
        } catch {
            return .failure(LabelError(message: error.localizedDescription))
        }
        writer.movieFragmentInterval = CMTime(value: Self.fragmentSeconds, timescale: 1)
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

        // Reset rings & writer-side scratch state before opening audio streams.
        micRing.reset()
        systemRing.reset()
        writerQueue.sync {
            self.tracks = DualTrackBuffer(stallFrames: Self.stallFrames)
            self.micResampler.reset()
            self.systemResampler.reset()
            self.micDrift.reset()
            self.systemDrift.reset()
            self.micResampledScratch.reserveCapacity(Self.sampleRate * 4)
            self.systemResampledScratch.reserveCapacity(Self.sampleRate * 4)
            self.interleavedScratch.reserveCapacity(Self.sampleRate * 8)
        }

        lock.withLock {
            self.outputURL = outputURL
            self.requestedMicUID = micDeviceUID
            self.assetWriter = writer
            self.writerInput = input
            self.formatDesc = desc
            self.writtenFrames = 0
            self.paused = false
            self.isStopping = false
            self.lastMicLevel = 0
            self.lastSystemLevel = 0
            self.onLevels = onLevels
        }

        // Start direct Core Audio HAL microphone capture (preserves call-app AEC and Bluetooth profiles).
        if case .failure(let error) = attachMicDevice(micID) {
            writer.cancelWriting()
            return .failure(error)
        }
        installDefaultInputWatcherIfNeeded()

        // Start system audio capture (Core Audio Process Tap on macOS 14.2+, SCKit fallback, or mic-only).
        let sysResult = await systemAudio.start(excludingBundleIDs: excludedBundleIDs, ring: systemRing)
        let sysOK: Bool
        let backendLabel: String
        switch sysResult {
        case .success(let backend):
            sysOK = true
            backendLabel = backend.rawValue
        case .failure:
            sysOK = false
            backendLabel = "none"
        }

        // Prevent idle system sleep while recording a meeting (3.5h bounded kernel assertion).
        sleepGuard.acquire(keepDisplayAwake: false, timeout: 3.5 * 3600)

        // Coalesced 1 Hz flush timer with generous leeway for Apple Silicon timer coalescing.
        let timer = DispatchSource.makeTimerSource(queue: writerQueue)
        timer.schedule(
            deadline: .now() + .milliseconds(Self.flushIntervalMs),
            repeating: .milliseconds(Self.flushIntervalMs),
            leeway: .milliseconds(Self.flushLeewayMs)
        )
        timer.setEventHandler { [weak self] in
            self?.flush()
        }
        timer.resume()
        self.flushTimer = timer

        Self.log.info("meeting recorder started (stereo, systemAudio=\(sysOK), backend=\(backendLabel, privacy: .public)) -> \(outputURL.lastPathComponent, privacy: .public)")
        return .success(sysOK)
    }

    func pause() {
        lock.withLock { paused = true }
    }

    func resume() {
        lock.withLock { paused = false }
    }

    func currentLevels() -> Levels {
        lock.withLock {
            let elapsed = Double(writtenFrames) / Double(Self.sampleRate)
            return Levels(
                mic: paused ? 0 : lastMicLevel,
                system: paused ? 0 : lastSystemLevel,
                elapsedSeconds: elapsed
            )
        }
    }

    func stop() async -> Result<(url: URL, durationSeconds: Double), LabelError> {
        flushTimer?.cancel()
        flushTimer = nil
        removeDefaultInputWatcher()
        detachMicDevice()
        await systemAudio.stop()
        sleepGuard.releaseAll()

        let (writer, input, url, frames): (AVAssetWriter?, AVAssetWriterInput?, URL?, Int64) = lock.withLock {
            isStopping = true
            onLevels = { _ in }
            return (assetWriter, writerInput, outputURL, writtenFrames)
        }

        writerQueue.sync {
            self.flush(everything: true)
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
        removeDefaultInputWatcher()
        detachMicDevice()
        systemAudio.stopSync()
        sleepGuard.releaseAll()

        let (writer, input, url): (AVAssetWriter?, AVAssetWriterInput?, URL?) = lock.withLock {
            isStopping = true
            onLevels = { _ in }
            return (assetWriter, writerInput, outputURL)
        }
        guard let writer, let input, let url else { return nil }
        writerQueue.sync {
            self.flush(everything: true)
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

    // MARK: Core Audio HAL Microphone Capture (Zero-Alloc, No VPIO, Untouched Hardware Buffer Size)

    private func attachMicDevice(_ deviceID: AudioDeviceID) -> Result<Void, LabelError> {
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        let fmtStatus = AudioObjectGetPropertyData(deviceID, &fmtAddr, 0, nil, &size, &asbd)
        guard fmtStatus == noErr, asbd.mSampleRate > 0 else {
            return .failure(LabelError(message: "Could not read microphone audio format (OSStatus \(fmtStatus))."))
        }

        let context = SystemAudioCapture.RealtimeIOContext(ring: micRing, format: asbd)
        lock.withLock {
            self.micDeviceID = deviceID
            self.micIOContext = context
        }

        var procID: AudioDeviceIOProcID?
        let clientData = Unmanaged.passUnretained(context).toOpaque()
        let createStatus = AudioDeviceCreateIOProcID(deviceID, SystemAudioCapture.realtimeHALCallback, clientData, &procID)
        guard createStatus == noErr, let procID else {
            lock.withLock {
                self.micDeviceID = kAudioObjectUnknown
                self.micIOContext = nil
            }
            return .failure(LabelError(message: "Could not attach microphone IOProc (OSStatus \(createStatus))."))
        }

        let startStatus = AudioDeviceStart(deviceID, procID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(deviceID, procID)
            lock.withLock {
                self.micDeviceID = kAudioObjectUnknown
                self.micIOContext = nil
            }
            return .failure(LabelError(message: "Could not start microphone capture (OSStatus \(startStatus))."))
        }

        // Listen for stream format changes or device disconnect on the active mic.
        let fmtListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refreshMicFormat()
        }
        let aliveListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleMicDeviceChange()
        }
        var aliveAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(deviceID, &fmtAddr, deviceListenerQueue, fmtListener)
        AudioObjectAddPropertyListenerBlock(deviceID, &aliveAddr, deviceListenerQueue, aliveListener)

        lock.withLock {
            self.micIOProcID = procID
            self.micFormatListener = fmtListener
            self.micAliveListener = aliveListener
        }
        Self.log.info("mic HAL IOProc started (dev=\(deviceID), rate=\(Int(asbd.mSampleRate))Hz, ch=\(asbd.mChannelsPerFrame))")
        return .success(())
    }

    private func detachMicDevice() {
        let (dev, proc, fmtBlock, aliveBlock, retainedContext) = lock.withLock { () -> (AudioDeviceID, AudioDeviceIOProcID?, AudioObjectPropertyListenerBlock?, AudioObjectPropertyListenerBlock?, SystemAudioCapture.RealtimeIOContext?) in
            defer {
                micDeviceID = kAudioObjectUnknown
                micIOProcID = nil
                micIOContext = nil
                micFormatListener = nil
                micAliveListener = nil
            }
            return (micDeviceID, micIOProcID, micFormatListener, micAliveListener, micIOContext)
        }
        guard dev != kAudioObjectUnknown else { return }
        if let fmtBlock {
            var fmtAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamFormat,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(dev, &fmtAddr, deviceListenerQueue, fmtBlock)
        }
        if let aliveBlock {
            var aliveAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(dev, &aliveAddr, deviceListenerQueue, aliveBlock)
        }
        if let proc {
            AudioDeviceStop(dev, proc)
            AudioDeviceDestroyIOProcID(dev, proc)
        }
        _ = retainedContext
    }

    private func installDefaultInputWatcherIfNeeded() {
        let shouldWatch = lock.withLock { requestedMicUID == nil }
        guard shouldWatch else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleMicDeviceChange()
        }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, deviceListenerQueue, block)
        lock.withLock { defaultInputListener = block }
    }

    private func removeDefaultInputWatcher() {
        guard let block = lock.withLock({ () -> AudioObjectPropertyListenerBlock? in
            defer { defaultInputListener = nil }
            return defaultInputListener
        }) else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, deviceListenerQueue, block)
    }

    private func refreshMicFormat() {
        let dev = lock.withLock { micDeviceID }
        guard dev != kAudioObjectUnknown else { return }
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(dev, &fmtAddr, 0, nil, &size, &asbd) == noErr, asbd.mSampleRate > 0 {
            lock.withLock { self.micIOContext }?.updateFormat(asbd)
            Self.log.info("mic HAL format updated: rate=\(Int(asbd.mSampleRate))Hz, ch=\(asbd.mChannelsPerFrame)")
        }
    }

    private func handleMicDeviceChange() {
        let (stopping, requestedUID, currentDev) = lock.withLock { (isStopping, requestedMicUID, micDeviceID) }
        guard !stopping else { return }
        guard let nextDev = Self.resolveInputDevice(uid: requestedUID), nextDev != currentDev else { return }
        Self.log.info("switching live meeting mic from device \(currentDev) -> \(nextDev)")
        detachMicDevice()
        _ = attachMicDevice(nextDev)
    }

    private static func resolveInputDevice(uid: String?) -> AudioDeviceID? {
        if let uid, !uid.isEmpty {
            var dev = AudioDeviceID(kAudioObjectUnknown)
            var cfUID: CFString = uid as CFString
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let status = withUnsafeMutablePointer(to: &cfUID) { uidPtr in
                AudioObjectGetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject),
                    &addr,
                    UInt32(MemoryLayout<CFString>.size),
                    uidPtr,
                    &size,
                    &dev
                )
            }
            if status == noErr, dev != kAudioObjectUnknown, hasInputStreams(dev) {
                return dev
            }
        }

        var defaultDev = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &defaultDev) == noErr,
              defaultDev != kAudioObjectUnknown,
              hasInputStreams(defaultDev)
        else { return nil }
        return defaultDev
    }

    private static func hasInputStreams(_ device: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr && size > 0
    }

    // MARK: Coalesced 1 Hz Writer Flush (Resample + Drift Alignment + Stereo AAC)

    private func flush(everything: Bool = false) {
        if everything { waitForWriter() }

        let (isPaused, input, format, startFrame, callback): (Bool, AVAssetWriterInput?, CMAudioFormatDescription?, Int64, @Sendable (Levels) -> Void) = lock.withLock {
            return (paused, writerInput, formatDesc, writtenFrames, onLevels)
        }

        // Drain & resample Mic using shared preallocated `drainScratch`.
        let micDrain = drainScratch.withUnsafeMutableBufferPointer { buf in
            micRing.drain(into: buf.baseAddress!, maxCount: buf.count)
        }
        if !isPaused || everything, micDrain.count > 0 {
            if micDrain.latestHostTimeNs > 0 {
                let durNs = UInt64((Double(micDrain.count) / max(1, micDrain.sampleRate)) * 1_000_000_000.0)
                let startAnchor = micDrain.latestHostTimeNs > durNs ? (micDrain.latestHostTimeNs - durNs) : micDrain.latestHostTimeNs
                micDrift.anchorIfNeeded(hostTimeNs: startAnchor)
                systemDrift.anchorIfNeeded(hostTimeNs: startAnchor)
            }
            micResampler.setSourceRate(micDrain.sampleRate)
            micResampledScratch.removeAll(keepingCapacity: true)
            let rateMult = micDrift.rateMultiplier
            drainScratch.withUnsafeBufferPointer { buf in
                let slice = UnsafeBufferPointer(start: buf.baseAddress!, count: micDrain.count)
                micResampler.process(slice, rateMultiplier: rateMult, into: &micResampledScratch)
            }
            micDrift.record(emittedCount: micResampledScratch.count, latestHostTimeNs: micDrain.latestHostTimeNs)
            micResampledScratch.withUnsafeBufferPointer { tracks.appendMic($0) }
        }

        // Drain & resample System Audio reusing the exact same `drainScratch` buffer.
        let sysDrain = drainScratch.withUnsafeMutableBufferPointer { buf in
            systemRing.drain(into: buf.baseAddress!, maxCount: buf.count)
        }
        if !isPaused || everything, sysDrain.count > 0 {
            if sysDrain.latestHostTimeNs > 0 {
                let durNs = UInt64((Double(sysDrain.count) / max(1, sysDrain.sampleRate)) * 1_000_000_000.0)
                let startAnchor = sysDrain.latestHostTimeNs > durNs ? (sysDrain.latestHostTimeNs - durNs) : sysDrain.latestHostTimeNs
                micDrift.anchorIfNeeded(hostTimeNs: startAnchor)
                systemDrift.anchorIfNeeded(hostTimeNs: startAnchor)
            }
            systemResampler.setSourceRate(sysDrain.sampleRate)
            systemResampledScratch.removeAll(keepingCapacity: true)
            let rateMult = systemDrift.rateMultiplier
            drainScratch.withUnsafeBufferPointer { buf in
                let slice = UnsafeBufferPointer(start: buf.baseAddress!, count: sysDrain.count)
                systemResampler.process(slice, rateMultiplier: rateMult, into: &systemResampledScratch)
            }
            systemDrift.record(emittedCount: systemResampledScratch.count, latestHostTimeNs: sysDrain.latestHostTimeNs)
            systemResampledScratch.withUnsafeBufferPointer { tracks.appendSystem($0) }
        }

        if !isPaused {
            lock.withLock {
                lastMicLevel = micDrain.rmsLevel
                lastSystemLevel = sysDrain.rmsLevel
            }
        }

        if isPaused && !everything {
            let elapsed = Double(startFrame) / Double(Self.sampleRate)
            callback(Levels(mic: 0, system: 0, elapsedSeconds: elapsed))
            return
        }

        var updatedFrames = startFrame
        if let input, let format, input.isReadyForMoreMediaData {
            let frameCount = tracks.drainInterleaved(flushingEverything: everything, into: &interleavedScratch)
            if frameCount > 0 {
                append(interleaved: interleavedScratch, frameCount: frameCount, startFrame: startFrame, input: input, format: format)
                updatedFrames = startFrame + Int64(frameCount)
                lock.withLock { writtenFrames = updatedFrames }
            }
        }

        let elapsed = Double(updatedFrames) / Double(Self.sampleRate)
        callback(Levels(
            mic: isPaused ? 0 : micDrain.rmsLevel,
            system: isPaused ? 0 : sysDrain.rmsLevel,
            elapsedSeconds: elapsed
        ))
    }

    private func waitForWriter() {
        let deadline = Date().addingTimeInterval(1)
        while let input = lock.withLock({ writerInput }), !input.isReadyForMoreMediaData, Date() < deadline {
            usleep(5_000)
        }
    }

    private func append(
        interleaved: [Float],
        frameCount: Int,
        startFrame: Int64,
        input: AVAssetWriterInput,
        format: CMAudioFormatDescription
    ) {
        let byteCount = frameCount * 2 * MemoryLayout<Float>.size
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
            presentationTimeStamp: CMTime(value: CMTimeValue(startFrame), timescale: CMTimeScale(Self.sampleRate)),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: format,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        if let sampleBuffer {
            input.append(sampleBuffer)
        }
    }
}
