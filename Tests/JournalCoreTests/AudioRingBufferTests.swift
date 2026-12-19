import Foundation
import Testing
@testable import JournalCore

struct AudioRingBufferTests {
    @Test func wrapsAroundCleanlyWithoutLosingSamples() {
        let ring = AudioRingBuffer(minimumCapacity: 1024, initialSampleRate: 48_000)
        #expect(ring.capacity == 1024)

        var scratch = [Float](repeating: 0, count: 1024)
        var nextIn = 0
        var nextOut = 0

        for step in 0..<25 {
            let chunkCount = 300 + (step % 7) * 19
            let input = (0..<chunkCount).map { Float(nextIn + $0) }
            nextIn += chunkCount
            input.withUnsafeBufferPointer { buf in
                ring.write(buf.baseAddress!, count: buf.count, sampleRate: 48_000, hostTimeNs: UInt64(step + 1) * 10_000_000)
            }

            let drained = scratch.withUnsafeMutableBufferPointer { dst in
                ring.drain(into: dst.baseAddress!, maxCount: 380)
            }
            for i in 0..<drained.count {
                #expect(scratch[i] == Float(nextOut + i))
            }
            nextOut += drained.count
        }

        // Drain the remainder
        while true {
            let drained = scratch.withUnsafeMutableBufferPointer { dst in
                ring.drain(into: dst.baseAddress!, maxCount: dst.count)
            }
            if drained.count == 0 { break }
            for i in 0..<drained.count {
                #expect(scratch[i] == Float(nextOut + i))
            }
            nextOut += drained.count
        }
        #expect(nextOut == nextIn)
    }

    @Test func downmixesInterleavedAndInt16InputsAccurately() {
        let ring = AudioRingBuffer(minimumCapacity: 1024, initialSampleRate: 48_000)
        let stereo: [Float] = [0.2, 0.6, -0.4, 0.4, 1.0, 0.0]
        stereo.withUnsafeBufferPointer { buf in
            ring.writeInterleavedFloat32(buf.baseAddress!, frameCount: 3, channels: 2, sampleRate: 48_000, hostTimeNs: 1)
        }
        var out = [Float](repeating: 0, count: 16)
        let d1 = out.withUnsafeMutableBufferPointer { ring.drain(into: $0.baseAddress!, maxCount: 16) }
        #expect(d1.count == 3)
        #expect(abs(out[0] - 0.4) < 1e-5)
        #expect(abs(out[1] - 0.0) < 1e-5)
        #expect(abs(out[2] - 0.5) < 1e-5)

        let int16Stereo: [Int16] = [16_384, 16_384, -16_384, 16_384]
        int16Stereo.withUnsafeBufferPointer { buf in
            ring.writeInterleavedInt16(buf.baseAddress!, frameCount: 2, channels: 2, sampleRate: 16_000, hostTimeNs: 2)
        }
        let d2 = out.withUnsafeMutableBufferPointer { ring.drain(into: $0.baseAddress!, maxCount: 16) }
        #expect(d2.count == 2)
        #expect(abs(out[0] - 0.5) < 1e-4)
        #expect(abs(out[1] - 0.0) < 1e-4)
    }

    @Test func resamplerPreservesSpeechBandSNRAndRejectsAliasing() {
        for sourceRate in [48_000.0, 44_100.0] {
            var resampler = PolyphaseResampler(sourceRate: sourceRate, targetRate: 16_000)
            let seconds = 1.0
            let nIn = Int(sourceRate * seconds)
            let freq = 1_000.0
            let input = (0..<nIn).map { i in
                Float(sin(2.0 * Double.pi * freq * Double(i) / sourceRate))
            }

            var output: [Float] = []
            output.reserveCapacity(20_000)
            // Feed in irregular chunk sizes to verify streaming phase continuity.
            var cursor = 0
            while cursor < input.count {
                let chunk = min(input.count - cursor, 1024 + (cursor % 513))
                input.withUnsafeBufferPointer { buf in
                    let slice = UnsafeBufferPointer(start: buf.baseAddress!.advanced(by: cursor), count: chunk)
                    resampler.process(slice, rateMultiplier: 1.0, into: &output)
                }
                cursor += chunk
            }

            // Skip filter warmup/tail and fit a 1 kHz sinusoid to measure true passband SNR.
            let trim = 100
            let steady = Array(output[trim..<(output.count - trim)])
            #expect(abs(output.count - 16_000) <= 16)

            var cSum = 0.0
            var sSum = 0.0
            for (i, sample) in steady.enumerated() {
                let angle = 2.0 * Double.pi * freq * Double(i) / 16_000.0
                cSum += Double(sample) * cos(angle)
                sSum += Double(sample) * sin(angle)
            }
            let a = 2.0 * cSum / Double(steady.count)
            let b = 2.0 * sSum / Double(steady.count)
            let amplitude = hypot(a, b)
            #expect(amplitude > 0.98 && amplitude < 1.02)

            var sigPower = 0.0
            var errPower = 0.0
            for (i, sample) in steady.enumerated() {
                let angle = 2.0 * Double.pi * freq * Double(i) / 16_000.0
                let ref = a * cos(angle) + b * sin(angle)
                let diff = Double(sample) - ref
                sigPower += ref * ref
                errPower += diff * diff
            }
            let snrDB = 10.0 * log10(sigPower / max(errPower, 1e-18))
            #expect(snrDB > 55.0)
        }

        // Anti-aliasing check: 14 kHz tone at 48 kHz must be strongly attenuated (naive decimation aliases to 2 kHz at 0 dB).
        var antiAlias = PolyphaseResampler(sourceRate: 48_000, targetRate: 16_000)
        let highTone = (0..<48_000).map { i in
            Float(sin(2.0 * Double.pi * 14_000.0 * Double(i) / 48_000.0))
        }
        var aliasedOut: [Float] = []
        highTone.withUnsafeBufferPointer { antiAlias.process($0, rateMultiplier: 1.0, into: &aliasedOut) }
        let steady = aliasedOut[100..<(aliasedOut.count - 100)]
        let rms = sqrt(steady.reduce(0.0) { $0 + Double($1 * $1) } / Double(steady.count))
        let attenuationDB = 20.0 * log10(max(rms, 1e-9) / (1.0 / sqrt(2.0)))
        #expect(attenuationDB < -55.0)
    }

    @Test func clockDriftTrackerHoldsLRDriftUnder10msOver60MinutesWith200ppmCrystalSkew() {
        // Simulate a 60-minute call where Mic crystal is +100 ppm fast (48,004.8 Hz)
        // and System Audio crystal is -100 ppm slow (47,995.2 Hz). Uncorrected drift = 720 ms!
        let targetRate = 16_000.0
        var micTracker = ClockDriftTracker(targetRate: targetRate)
        var sysTracker = ClockDriftTracker(targetRate: targetRate)

        let anchorNs: UInt64 = 1_000_000_000
        micTracker.anchorIfNeeded(hostTimeNs: anchorNs)
        sysTracker.anchorIfNeeded(hostTimeNs: anchorNs)

        var micEmitted = 0
        var sysEmitted = 0
        var micPendingNative = 0.0
        var sysPendingNative = 0.0
        var maxDriftMs = 0.0

        // Step once per second for 3,600 seconds (1 hour) with exact fractional phase carryover.
        for sec in 1...3600 {
            let hostNs = anchorNs + UInt64(sec) * 1_000_000_000
            let micMult = micTracker.rateMultiplier
            let sysMult = sysTracker.rateMultiplier

            // Actual hardware frames produced during this 1-second wall interval:
            micPendingNative += 48_000.0 * (1.0 + 100e-6)
            sysPendingNative += 48_000.0 * (1.0 - 100e-6)

            // Exact integer frames emitted by PolyphaseResampler with step = (48000 / 16000) * mult:
            let micStep = 3.0 * micMult
            let sysStep = 3.0 * sysMult
            let micOut = Int(floor(micPendingNative / micStep))
            let sysOut = Int(floor(sysPendingNative / sysStep))
            micPendingNative -= Double(micOut) * micStep
            sysPendingNative -= Double(sysOut) * sysStep

            micEmitted += micOut
            sysEmitted += sysOut

            micTracker.record(emittedCount: micOut, latestHostTimeNs: hostNs)
            sysTracker.record(emittedCount: sysOut, latestHostTimeNs: hostNs)

            let driftMs = abs(Double(micEmitted - sysEmitted)) / targetRate * 1000.0
            if driftMs > maxDriftMs { maxDriftMs = driftMs }
        }

        #expect(maxDriftMs < 10.0)
    }

    @Test func dualTrackBufferDrainInterleavedPreservesChannelIsolation() {
        var buffer = DualTrackBuffer(stallFrames: 100)
        buffer.appendMic([1, 2, 3, 4])
        buffer.appendSystem([-10, -20, -30, -40])

        var interleaved: [Float] = []
        interleaved.reserveCapacity(16)
        let frames = buffer.drainInterleaved(into: &interleaved)
        #expect(frames == 4)
        #expect(interleaved == [1, -10, 2, -20, 3, -30, 4, -40])
        #expect(buffer.pendingFrames == 0)
    }
}
