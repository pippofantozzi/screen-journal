import AVFoundation
import CoreMedia
import Foundation
import JournalCore
import os
import ScreenCaptureKit

/// Audio-only ScreenCaptureKit stream capturing system audio (remote meeting participants) at 16 kHz mono Float32.
/// Reuses the Screen & System Audio Recording grant Screen Journal already holds — no extra permission or virtual driver.
final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let sampleRate = 16_000
    private static let log = Logger(subsystem: "com.filippofantozzi.ScreenJournal", category: "system-audio")

    private var stream: SCStream?
    private let queue = DispatchQueue(label: "com.filippofantozzi.ScreenJournal.system-audio")
    private let lock = NSLock()
    private var onSamples: @Sendable ([Float]) -> Void = { _ in }
    private var excludedBundleIDs: Set<String> = []
    private var isStopped = false

    func start(excludingBundleIDs excluded: Set<String>, onSamples: @escaping @Sendable ([Float]) -> Void) async -> Result<Void, LabelError> {
        lock.withLock {
            self.excludedBundleIDs = excluded
            self.onSamples = onSamples
            self.isStopped = false
        }
        return await openStream()
    }

    private func openStream() async -> Result<Void, LabelError> {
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
            // Minimal video frame configuration so ScreenCaptureKit stays focused on audio with near-zero CPU cost.
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            config.showsCursor = false
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = Self.sampleRate
            config.channelCount = 1

            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
            try await stream.startCapture()
            let stoppedMeanwhile = lock.withLock {
                if isStopped { return true }
                self.stream = stream
                return false
            }
            if stoppedMeanwhile {
                try? await stream.stopCapture()
                return .failure(LabelError(message: "System audio capture was stopped."))
            }
            Self.log.info("system audio capture started (16 kHz mono)")
            return .success(())
        } catch {
            Self.log.error("system audio start failed: \(error.localizedDescription, privacy: .public)")
            return .failure(LabelError(message: error.localizedDescription))
        }
    }

    func stop() async {
        lock.withLock {
            isStopped = true
            onSamples = { _ in }
        }
        if let stream = takeStream() {
            try? await stream.stopCapture()
        }
    }

    private func takeStream() -> SCStream? {
        lock.withLock {
            defer { stream = nil }
            return stream
        }
    }

    func stopSync() {
        lock.withLock {
            isStopped = true
            onSamples = { _ in }
        }
        if let stream = takeStream() {
            let sem = DispatchSemaphore(value: 0)
            stream.stopCapture { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 1.5)
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        let handler = lock.withLock { isStopped ? nil : onSamples }
        guard let handler else { return }
        guard let floats = Self.extractMonoFloat32(from: sampleBuffer), !floats.isEmpty else { return }
        handler(floats)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Self.log.error("system audio stopped with error: \(error.localizedDescription, privacy: .public)")
        let endedByUser = (error as NSError).domain == SCStreamErrorDomain
            && (error as NSError).code == SCStreamError.Code.userStopped.rawValue
        let current = lock.withLock {
            guard self.stream === stream, !isStopped else { return false }
            self.stream = nil
            return true
        }
        guard current, !endedByUser else { return }
        Task { await self.reopenAfterFailure() }
    }

    private func reopenAfterFailure() async {
        for attempt in 1...5 {
            try? await Task.sleep(for: .seconds(attempt))
            if lock.withLock({ isStopped }) { return }
            if case .success = await openStream() {
                Self.log.info("system audio capture resumed after \(attempt) attempt(s)")
                return
            }
        }
        Self.log.error("system audio capture could not be resumed")
    }

    private static func extractMonoFloat32(from sampleBuffer: CMSampleBuffer) -> [Float]? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee
        else { return nil }
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return nil }

        var blockBuffer: CMBlockBuffer?
        let audioBufferListSize = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size * max(0, Int(asbd.mChannelsPerFrame) - 1)
        let rawList = UnsafeMutableRawPointer.allocate(byteCount: audioBufferListSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawList.deallocate() }
        let listPtr = rawList.bindMemory(to: AudioBufferList.self, capacity: 1)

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
        guard status == noErr else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(listPtr)
        guard let first = buffers.first, let dataPtr = first.mData else { return nil }
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let channels = max(1, Int(asbd.mChannelsPerFrame))

        if isFloat {
            if isNonInterleaved || channels == 1 {
                let count = min(frameCount, Int(first.mDataByteSize) / MemoryLayout<Float>.size)
                let ptr = dataPtr.bindMemory(to: Float.self, capacity: count)
                return Array(UnsafeBufferPointer(start: ptr, count: count))
            } else {
                let totalFloats = Int(first.mDataByteSize) / MemoryLayout<Float>.size
                let frames = min(frameCount, totalFloats / channels)
                let ptr = dataPtr.bindMemory(to: Float.self, capacity: frames * channels)
                var mono = [Float](repeating: 0, count: frames)
                for i in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels { sum += ptr[i * channels + c] }
                    mono[i] = sum / Float(channels)
                }
                return mono
            }
        } else if asbd.mBitsPerChannel == 16 {
            let totalSamples = Int(first.mDataByteSize) / MemoryLayout<Int16>.size
            let frames = min(frameCount, totalSamples / channels)
            let ptr = dataPtr.bindMemory(to: Int16.self, capacity: frames * channels)
            var mono = [Float](repeating: 0, count: frames)
            for i in 0..<frames {
                var sum: Float = 0
                for c in 0..<channels { sum += Float(ptr[i * channels + c]) / 32_768.0 }
                mono[i] = sum / Float(channels)
            }
            return mono
        }
        return nil
    }
}
