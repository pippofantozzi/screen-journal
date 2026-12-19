import AVFoundation
import CoreAudio
import CoreMedia
import Darwin
import Foundation
import JournalCore
import os
import ScreenCaptureKit

/// Low-overhead system audio capture (remote meeting participants) feeding a preallocated `AudioRingBuffer`.
///
/// Primary path (macOS 14.2+): Core Audio Process Tap (`AudioHardwareCreateProcessTap`) inside a private
/// tap-only aggregate device at 4096-frame HAL buffers — zero ScreenCaptureKit, zero `replayd`, zero GPU,
/// zero WindowServer compositing, and zero steady-state heap allocations on the audio callback thread.
///
/// Fallback path (macOS 14.0–14.1, or if Process Tap creation is denied while Screen Recording is granted):
/// audio-only ScreenCaptureKit stream writing directly into the same `AudioRingBuffer`.
final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let fallbackSampleRate = 16_000
    private static let preferredTapBufferFrames: UInt32 = 4096
    private static let log = Logger(subsystem: "com.filippofantozzi.ScreenJournal", category: "system-audio")

    enum Backend: String, Sendable {
        case coreAudioProcessTap
        case screenCaptureKitFallback
    }

    private let lock = NSLock()
    private var ring: AudioRingBuffer?
    private var excludedBundleIDs: Set<String> = []
    private var isStopped = false
    private(set) var activeBackend: Backend?

    /// Real-time C-callback context passed via raw pointer to `AudioDeviceCreateIOProcID`
    /// so Core Audio's I/O thread does zero ObjC block thunks and zero Swift ARC traffic.
    final class RealtimeIOContext: @unchecked Sendable {
        let ring: AudioRingBuffer
        private var lock = os_unfair_lock()
        private var format = AudioStreamBasicDescription()

        init(ring: AudioRingBuffer, format: AudioStreamBasicDescription) {
            self.ring = ring
            self.format = format
        }

        func updateFormat(_ value: AudioStreamBasicDescription) {
            os_unfair_lock_lock(&lock)
            format = value
            os_unfair_lock_unlock(&lock)
        }

        @inline(__always)
        func snapshotFormat() -> AudioStreamBasicDescription {
            os_unfair_lock_lock(&lock)
            let value = format
            os_unfair_lock_unlock(&lock)
            return value
        }
    }

    // Core Audio Process Tap state (macOS 14.2+)
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var ioContext: RealtimeIOContext?
    private var formatListenerBlock: AudioObjectPropertyListenerBlock?
    private var formatListenerQueue: DispatchQueue?

    // ScreenCaptureKit fallback state
    private var scStream: SCStream?
    private lazy var scQueue = DispatchQueue(label: "com.filippofantozzi.ScreenJournal.system-audio-sc", qos: .utility)

    deinit {
        teardownProcessTap()
    }

    func start(
        excludingBundleIDs excluded: Set<String>,
        ring: AudioRingBuffer
    ) async -> Result<Backend, LabelError> {
        lock.withLock {
            self.excludedBundleIDs = excluded
            self.ring = ring
            self.isStopped = false
            self.activeBackend = nil
        }

        if #available(macOS 14.2, *) {
            switch startProcessTap(excludingBundleIDs: excluded, ring: ring) {
            case .success:
                lock.withLock { activeBackend = .coreAudioProcessTap }
                return .success(.coreAudioProcessTap)
            case .failure(let error):
                Self.log.warning("Core Audio Process Tap unavailable (\(error.message, privacy: .public)); trying ScreenCaptureKit fallback")
            }
        }

        switch await startScreenCaptureFallback() {
        case .success:
            lock.withLock { activeBackend = .screenCaptureKitFallback }
            return .success(.screenCaptureKitFallback)
        case .failure(let error):
            return .failure(error)
        }
    }

    func stop() async {
        lock.withLock {
            isStopped = true
            ring = nil
        }
        teardownProcessTap()
        if let stream = takeSCStream() {
            try? await stream.stopCapture()
        }
    }

    func stopSync() {
        lock.withLock {
            isStopped = true
            ring = nil
        }
        teardownProcessTap()
        if let stream = takeSCStream() {
            let sem = DispatchSemaphore(value: 0)
            stream.stopCapture { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 1.5)
        }
    }

    // MARK: Core Audio Process Tap (macOS 14.2+)

    @available(macOS 14.2, *)
    private func startProcessTap(excludingBundleIDs excluded: Set<String>, ring: AudioRingBuffer) -> Result<Void, LabelError> {
        var allExcluded = excluded
        if let ownBundle = Bundle.main.bundleIdentifier, !ownBundle.isEmpty {
            allExcluded.insert(ownBundle)
        }
        let excludedObjectIDs = Self.resolveExcludedProcessObjectIDs(bundleIDs: allExcluded)

        let description = CATapDescription(monoGlobalTapButExcludeProcesses: excludedObjectIDs)
        description.name = "ScreenJournalMeetingTap"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        if #available(macOS 26.0, *), !allExcluded.isEmpty {
            description.bundleIDs = Array(allExcluded)
            description.isProcessRestoreEnabled = true
        }

        var createdTapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(description, &createdTapID)
        guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else {
            return .failure(LabelError(message: "AudioHardwareCreateProcessTap failed (OSStatus \(tapStatus))."))
        }

        var asbd = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let fmtStatus = AudioObjectGetPropertyData(createdTapID, &formatAddr, 0, nil, &asbdSize, &asbd)
        if fmtStatus != noErr || asbd.mSampleRate <= 0 {
            asbd = AudioStreamBasicDescription(
                mSampleRate: 48_000,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4,
                mFramesPerPacket: 1,
                mBytesPerFrame: 4,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 32,
                mReserved: 0
            )
        }
        ring.reset(sampleRate: asbd.mSampleRate)

        // Private tap-only aggregate device: does not attach any hardware output sub-device,
        // so speakers, AirPods, and Bluetooth profiles are never disturbed.
        let aggDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "ScreenJournalSystemAudioTap",
            kAudioAggregateDeviceUIDKey: "com.filippofantozzi.ScreenJournal.tap.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: false,
                ],
            ],
        ]

        var createdAggID: AudioObjectID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDescription as CFDictionary, &createdAggID)
        guard aggStatus == noErr, createdAggID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(createdTapID)
            return .failure(LabelError(message: "AudioHardwareCreateAggregateDevice failed (OSStatus \(aggStatus))."))
        }

        // Larger HAL buffer on our private aggregate device reduces IPC wakeups ~8x with zero effect on other apps.
        let actualBufferFrames = Self.setPrivateDeviceBufferFrames(createdAggID, target: Self.preferredTapBufferFrames)

        // Store state before starting IOProc so callbacks see the initialized format.
        let context = RealtimeIOContext(ring: ring, format: asbd)
        lock.withLock {
            self.tapID = createdTapID
            self.aggregateID = createdAggID
            self.ioContext = context
        }

        // Watch format/rate changes on the tap (e.g. speakers <-> AirPods switch mid-meeting).
        let listenerQueue = DispatchQueue(label: "com.filippofantozzi.ScreenJournal.tap-format", qos: .utility)
        let listenerBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refreshTapFormat()
        }
        var watchAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(createdTapID, &watchAddr, listenerQueue, listenerBlock)

        // Zero-allocation, zero-ARC C function pointer HAL IOProc writing directly into `ring`.
        var createdProcID: AudioDeviceIOProcID?
        let clientData = Unmanaged.passUnretained(context).toOpaque()
        let procStatus = AudioDeviceCreateIOProcID(createdAggID, Self.realtimeHALCallback, clientData, &createdProcID)
        guard procStatus == noErr, let createdProcID else {
            AudioObjectRemovePropertyListenerBlock(createdTapID, &watchAddr, listenerQueue, listenerBlock)
            AudioHardwareDestroyAggregateDevice(createdAggID)
            AudioHardwareDestroyProcessTap(createdTapID)
            lock.withLock {
                self.tapID = kAudioObjectUnknown
                self.aggregateID = kAudioObjectUnknown
                self.ioContext = nil
            }
            return .failure(LabelError(message: "AudioDeviceCreateIOProcID failed (OSStatus \(procStatus))."))
        }

        let startStatus = AudioDeviceStart(createdAggID, createdProcID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(createdAggID, createdProcID)
            AudioObjectRemovePropertyListenerBlock(createdTapID, &watchAddr, listenerQueue, listenerBlock)
            AudioHardwareDestroyAggregateDevice(createdAggID)
            AudioHardwareDestroyProcessTap(createdTapID)
            lock.withLock {
                self.tapID = kAudioObjectUnknown
                self.aggregateID = kAudioObjectUnknown
                self.ioContext = nil
            }
            return .failure(LabelError(message: "AudioDeviceStart on tap aggregate failed (OSStatus \(startStatus))."))
        }

        let stoppedMeanwhile = lock.withLock { () -> Bool in
            self.ioProcID = createdProcID
            self.formatListenerBlock = listenerBlock
            self.formatListenerQueue = listenerQueue
            return self.isStopped
        }
        if stoppedMeanwhile {
            teardownProcessTap()
            return .failure(LabelError(message: "System audio capture was stopped."))
        }

        Self.log.info("system audio started via Core Audio Process Tap (rate=\(Int(asbd.mSampleRate))Hz, ch=\(asbd.mChannelsPerFrame), buf=\(actualBufferFrames))")
        return .success(())
    }

    private func refreshTapFormat() {
        let currentTap = lock.withLock { tapID }
        guard currentTap != kAudioObjectUnknown else { return }
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(currentTap, &addr, 0, nil, &size, &asbd) == noErr, asbd.mSampleRate > 0 {
            lock.withLock { self.ioContext }?.updateFormat(asbd)
            Self.log.info("system audio tap format updated: rate=\(Int(asbd.mSampleRate))Hz, ch=\(asbd.mChannelsPerFrame)")
        }
    }

    private func teardownProcessTap() {
        let (tap, agg, proc, block, queue, retainedContext) = lock.withLock { () -> (AudioObjectID, AudioObjectID, AudioDeviceIOProcID?, AudioObjectPropertyListenerBlock?, DispatchQueue?, RealtimeIOContext?) in
            defer {
                tapID = kAudioObjectUnknown
                aggregateID = kAudioObjectUnknown
                ioProcID = nil
                ioContext = nil
                formatListenerBlock = nil
                formatListenerQueue = nil
            }
            return (tapID, aggregateID, ioProcID, formatListenerBlock, formatListenerQueue, ioContext)
        }
        if let proc, agg != kAudioObjectUnknown {
            AudioDeviceStop(agg, proc)
            AudioDeviceDestroyIOProcID(agg, proc)
        }
        // Keep `retainedContext` alive until after AudioDeviceDestroyIOProcID completes synchronously.
        _ = retainedContext
        if let block, let queue, tap != kAudioObjectUnknown {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioTapPropertyFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(tap, &addr, queue, block)
        }
        if agg != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(agg)
        }
        if tap != kAudioObjectUnknown {
            if #available(macOS 14.2, *) {
                AudioHardwareDestroyProcessTap(tap)
            }
        }
    }

    private static func setPrivateDeviceBufferFrames(_ device: AudioObjectID, target: UInt32) -> UInt32 {
        var desired = target
        var rangeAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSizeRange,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var range = AudioValueRange()
        var rangeSize = UInt32(MemoryLayout<AudioValueRange>.size)
        if AudioObjectGetPropertyData(device, &rangeAddr, 0, nil, &rangeSize, &range) == noErr {
            desired = UInt32(min(max(Double(target), range.mMinimum), range.mMaximum))
        }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectSetPropertyData(device, &addr, 0, nil, size, &desired)
        var actual: UInt32 = desired
        _ = AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &actual)
        return actual
    }

    /// Maps excluded bundle IDs (plus own PID) to Core Audio `AudioObjectID`s for `CATapDescription`.
    private static func resolveExcludedProcessObjectIDs(bundleIDs: Set<String>) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var objects = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else {
            return []
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        var excluded: [AudioObjectID] = []
        for obj in objects {
            var pidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var pid: Int32 = 0
            var pidSize = UInt32(MemoryLayout<Int32>.size)
            if AudioObjectGetPropertyData(obj, &pidAddr, 0, nil, &pidSize, &pid) == noErr, pid == ownPID {
                excluded.append(obj)
                continue
            }

            var bAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyBundleID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var value: Unmanaged<CFString>?
            var bSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            if AudioObjectGetPropertyData(obj, &bAddr, 0, nil, &bSize, &value) == noErr,
               let cfStr = value?.takeRetainedValue() {
                let bundle = cfStr as String
                if bundleIDs.contains(bundle) {
                    excluded.append(obj)
                }
            }
        }
        return excluded
    }

    // MARK: ScreenCaptureKit Fallback (macOS 14.0–14.1 or Process Tap denied)

    private func startScreenCaptureFallback() async -> Result<Void, LabelError> {
        let excluded = lock.withLock { excludedBundleIDs }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let display = content.displays.first else {
                return .failure(LabelError(message: "No display available for system audio capture."))
            }
            let ownBundle = Bundle.main.bundleIdentifier
            let hiddenApps = content.applications.filter {
                $0.bundleIdentifier == ownBundle || excluded.contains($0.bundleIdentifier)
            }
            let filter = SCContentFilter(display: display, excludingApplications: hiddenApps, exceptingWindows: [])

            let config = SCStreamConfiguration()
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            config.showsCursor = false
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = Self.fallbackSampleRate
            config.channelCount = 1

            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: scQueue)
            try await stream.startCapture()
            let stoppedMeanwhile = lock.withLock { () -> Bool in
                if isStopped { return true }
                self.scStream = stream
                return false
            }
            if stoppedMeanwhile {
                try? await stream.stopCapture()
                return .failure(LabelError(message: "System audio capture was stopped."))
            }
            Self.log.info("system audio started via ScreenCaptureKit fallback (16 kHz mono)")
            return .success(())
        } catch {
            Self.log.error("system audio fallback failed: \(error.localizedDescription, privacy: .public)")
            return .failure(LabelError(message: error.localizedDescription))
        }
    }

    private func takeSCStream() -> SCStream? {
        lock.withLock {
            defer { scStream = nil }
            return scStream
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        guard let ring = lock.withLock({ isStopped ? nil : ring }) else { return }
        Self.ingestSampleBuffer(sampleBuffer, into: ring)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Self.log.error("system audio fallback stopped with error: \(error.localizedDescription, privacy: .public)")
        let endedByUser = (error as NSError).domain == SCStreamErrorDomain
            && (error as NSError).code == SCStreamError.Code.userStopped.rawValue
        let current = lock.withLock { () -> Bool in
            guard self.scStream === stream, !isStopped else { return false }
            self.scStream = nil
            return true
        }
        guard current, !endedByUser else { return }
        Task { await self.reopenFallbackAfterFailure() }
    }

    private func reopenFallbackAfterFailure() async {
        for attempt in 1...5 {
            try? await Task.sleep(for: .seconds(attempt))
            if lock.withLock({ isStopped }) { return }
            if case .success = await startScreenCaptureFallback() {
                Self.log.info("system audio fallback resumed after \(attempt) attempt(s)")
                return
            }
        }
        Self.log.error("system audio fallback could not be resumed")
    }

    // MARK: Shared Zero-Allocation Audio Ingestion Helpers

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    @inline(__always)
    static func hostTimeToNanoseconds(_ hostTime: UInt64) -> UInt64 {
        let raw = hostTime > 0 ? hostTime : mach_absolute_time()
        return raw &* UInt64(timebase.numer) / UInt64(timebase.denom)
    }

    /// C-convention HAL I/O callback: zero Swift ARC traffic, zero ObjC blocks, zero heap allocations.
    static let realtimeHALCallback: AudioDeviceIOProc = { _, _, inInputData, inInputTime, _, _, inClientData in
        guard let inClientData else { return noErr }
        let ctx = Unmanaged<RealtimeIOContext>.fromOpaque(inClientData).takeUnretainedValue()
        let hostNs = hostTimeToNanoseconds(inInputTime.pointee.mHostTime)
        ingestAudioBufferList(inInputData, asbd: ctx.snapshotFormat(), hostTimeNs: hostNs, into: ctx.ring)
        return noErr
    }

    /// Zero-allocation, zero-witness ingestion from a Core Audio `AudioBufferList` directly into `AudioRingBuffer`.
    static func ingestAudioBufferList(
        _ inputData: UnsafePointer<AudioBufferList>,
        asbd: AudioStreamBasicDescription,
        hostTimeNs: UInt64,
        into ring: AudioRingBuffer
    ) {
        let bufferCount = Int(inputData.pointee.mNumberBuffers)
        guard bufferCount > 0 else { return }
        let sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 48_000
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        let firstBuf = inputData.pointee.mBuffers
        if isFloat {
            if isNonInterleaved && bufferCount > 1 {
                let frameCount = Int(firstBuf.mDataByteSize) / MemoryLayout<Float>.size
                guard frameCount > 0 else { return }
                let chCount = min(bufferCount, 16)
                let rawBase = UnsafeRawPointer(inputData)
                let buffersOffset = MemoryLayout<AudioBufferList>.offset(of: \AudioBufferList.mBuffers)!
                let bufPtr = rawBase.advanced(by: buffersOffset).assumingMemoryBound(to: AudioBuffer.self)
                withUnsafeTemporaryAllocation(of: UnsafePointer<Float>.self, capacity: chCount) { ptrs in
                    var valid = 0
                    for i in 0..<chCount {
                        if let base = bufPtr[i].mData {
                            ptrs[valid] = UnsafePointer(base.assumingMemoryBound(to: Float.self))
                            valid += 1
                        }
                    }
                    if valid > 0, let base = ptrs.baseAddress {
                        ring.writeNonInterleavedFloat32(
                            channels: base,
                            channelCount: valid,
                            frameCount: frameCount,
                            sampleRate: sampleRate,
                            hostTimeNs: hostTimeNs
                        )
                    }
                }
            } else if let data = firstBuf.mData {
                let channels = max(1, Int(firstBuf.mNumberChannels))
                let totalFloats = Int(firstBuf.mDataByteSize) / MemoryLayout<Float>.size
                let frameCount = totalFloats / channels
                guard frameCount > 0 else { return }
                ring.writeInterleavedFloat32(
                    data.assumingMemoryBound(to: Float.self),
                    frameCount: frameCount,
                    channels: channels,
                    sampleRate: sampleRate,
                    hostTimeNs: hostTimeNs
                )
            }
        } else if asbd.mBitsPerChannel == 16, let data = firstBuf.mData {
            let channels = max(1, Int(firstBuf.mNumberChannels))
            let totalSamples = Int(firstBuf.mDataByteSize) / MemoryLayout<Int16>.size
            let frameCount = totalSamples / channels
            guard frameCount > 0 else { return }
            ring.writeInterleavedInt16(
                data.assumingMemoryBound(to: Int16.self),
                frameCount: frameCount,
                channels: channels,
                sampleRate: sampleRate,
                hostTimeNs: hostTimeNs
            )
        }
    }

    private static func ingestSampleBuffer(_ sampleBuffer: CMSampleBuffer, into ring: AudioRingBuffer) {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee
        else { return }
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return }

        var blockBuffer: CMBlockBuffer?
        let chCount = max(1, Int(asbd.mChannelsPerFrame))
        let audioBufferListSize = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size * max(0, chCount - 1)
        withUnsafeTemporaryAllocation(byteCount: audioBufferListSize, alignment: MemoryLayout<AudioBufferList>.alignment) { rawBuf in
            guard let rawBase = rawBuf.baseAddress else { return }
            let listPtr = rawBase.bindMemory(to: AudioBufferList.self, capacity: 1)
            let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sampleBuffer,
                bufferListSizeNeededOut: nil,
                bufferListOut: listPtr,
                bufferListSize: audioBufferListSize,
                blockBufferAllocator: nil,
                blockBufferMemoryAllocator: nil,
                flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
                blockBufferOut: &blockBuffer
            )
            guard status == noErr else { return }
            let hostNs = hostTimeToNanoseconds(mach_absolute_time())
            ingestAudioBufferList(listPtr, asbd: asbd, hostTimeNs: hostNs, into: ring)
        }
    }
}
