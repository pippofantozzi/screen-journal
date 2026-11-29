import AVFoundation
import Foundation
import JournalCore

/// Disk persistence for `~/ScreenJournal/meetings/` and `~/ScreenJournal/people.json`.
struct MeetingStore: Sendable {
    let root: URL
    var timeZone: TimeZone { .current }

    static let `default` = MeetingStore(root: JournalStore.default.root)

    var meetingsDir: URL { root.appending(path: "meetings") }
    var peopleURL: URL { root.appending(path: "people.json") }
    var clipsDir: URL { root.appending(path: "people/clips") }

    func meetingDir(_ id: String) -> URL { meetingsDir.appending(path: id) }
    func audioURL(for id: String, filename: String = "audio.m4a") -> URL { meetingDir(id).appending(path: filename) }
    func jsonURL(for id: String) -> URL { meetingDir(id).appending(path: "meeting.json") }
    func transcriptURL(for id: String) -> URL { meetingDir(id).appending(path: "transcript.md") }
    func notesURL(for id: String) -> URL { meetingDir(id).appending(path: "notes.md") }
    func clipURL(filename: String) -> URL { clipsDir.appending(path: filename) }
    func chunkURL(_ key: TranscriptChunkKey, meetingID: String) -> URL { chunksDir(for: meetingID).appending(path: key.filename) }
    private func chunksDir(for id: String) -> URL { meetingDir(id).appending(path: "chunks") }

    private static let peopleWriter = NSLock()

    // MARK: People

    func loadPeople() -> PeopleDirectory {
        guard let data = try? Data(contentsOf: peopleURL),
              let decoded = try? PeopleDirectory.decode(from: data)
        else { return PeopleDirectory() }
        return decoded
    }

    /// The only way `people.json` is written: the change is applied to what is on disk right now, never to a stale copy.
    @discardableResult
    func updatePeople(_ change: (PeopleDirectory) -> PeopleDirectory) -> Result<PeopleDirectory, LabelError> {
        Self.peopleWriter.withLock {
            let current = loadPeople()
            let updated = change(current)
            guard updated != current else { return .success(current) }
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try updated.encode().write(to: peopleURL, options: .atomic)
                return .success(updated)
            } catch {
                return .failure(LabelError(message: error.localizedDescription))
            }
        }
    }

    /// Cuts the speaker's cleanest stretch out of the meeting audio and files it as the person's voice clip.
    func saveVoiceClip(of slot: SpeakerSlot, in record: MeetingRecord, for personID: UUID) async -> Result<String, LabelError> {
        guard let audioFilename = record.audioFilename, let range = slot.voiceClipRange else {
            return .failure(LabelError(message: "No audio of this speaker to keep."))
        }
        let clipFilename = "\(personID.uuidString).m4a"
        do {
            let decoded = try await MeetingAudioCodec.readAudio(at: audioURL(for: record.id, filename: audioFilename))
            let track = record.isStereoDualTrack && decoded.isStereo ? decoded.right : decoded.channel(.monoMix)
            let first = max(0, Int(range.lowerBound * Double(decoded.sampleRate)))
            let last = min(track.count, Int(range.upperBound * Double(decoded.sampleRate)))
            guard last - first > decoded.sampleRate else {
                return .failure(LabelError(message: "Too little audio of this speaker to keep."))
            }
            try await MeetingAudioCodec.writeM4A(samples: track[first..<last], to: clipURL(filename: clipFilename), sampleRate: decoded.sampleRate)
            return .success(clipFilename)
        } catch {
            return .failure(LabelError(message: error.localizedDescription))
        }
    }

    func deleteClip(filename: String?) {
        guard let filename, !filename.isEmpty else { return }
        try? FileManager.default.removeItem(at: clipURL(filename: filename))
    }

    // MARK: Meetings

    func uniqueFolderID(startedAt: Date, appName: String?, title: String?) -> String {
        let base = MeetingRecord.folderID(startedAt: startedAt, appName: appName, title: title, timeZone: timeZone)
        let fm = FileManager.default
        if !fm.fileExists(atPath: meetingDir(base).path) { return base }
        for suffix in 2...99 {
            let candidate = "\(base)-\(suffix)"
            if !fm.fileExists(atPath: meetingDir(candidate).path) { return candidate }
        }
        return "\(base)-\(UUID().uuidString.prefix(6))"
    }

    func listMeetings() -> [MeetingRecord] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: meetingsDir.path) else { return [] }
        let records = names
            .filter { !$0.hasPrefix(".") }
            .compactMap { loadMeeting(id: $0) }
        return records.sorted { $0.startedAt > $1.startedAt }
    }

    func loadMeeting(id: String) -> MeetingRecord? {
        guard let data = try? Data(contentsOf: jsonURL(for: id)) else { return nil }
        return try? MeetingRecord.decode(from: data)
    }

    func saveMeeting(_ record: MeetingRecord) throws {
        let dir = meetingDir(record.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let jsonData = try record.encode(timeZone: timeZone)
        try jsonData.write(to: jsonURL(for: record.id), options: .atomic)
        if !record.segments.isEmpty {
            try record.transcriptMarkdown(timeZone: timeZone)
                .write(to: transcriptURL(for: record.id), atomically: true, encoding: .utf8)
        }
        if record.analysis != nil {
            try record.notesMarkdown(timeZone: timeZone)
                .write(to: notesURL(for: record.id), atomically: true, encoding: .utf8)
        }
    }

    func loadChunk(_ key: TranscriptChunkKey, meetingID: String) -> [TranscriptSegment]? {
        guard let data = try? Data(contentsOf: chunkURL(key, meetingID: meetingID)) else { return nil }
        return try? JSONDecoder().decode([TranscriptSegment].self, from: data)
    }

    func saveChunk(_ segments: [TranscriptSegment], key: TranscriptChunkKey, meetingID: String) {
        try? FileManager.default.createDirectory(at: chunksDir(for: meetingID), withIntermediateDirectories: true)
        try? JSONEncoder().encode(segments).write(to: chunkURL(key, meetingID: meetingID), options: .atomic)
    }

    func clearChunks(meetingID: String) {
        try? FileManager.default.removeItem(at: chunksDir(for: meetingID))
    }

    func deleteMeeting(id: String) throws {
        let dir = meetingDir(id)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    func meetings(onDay day: String) -> [DayDigest.MeetingLink] {
        listMeetings()
            .filter { $0.dayStamp(timeZone: timeZone) == day && $0.status == .ready }
            .map { DayDigest.MeetingLink(id: $0.id, title: $0.title, startedAt: $0.startedAt, durationSeconds: $0.durationSeconds) }
    }

    /// Removes `audio.m4a` older than `keepDays`, while keeping `notes.md`, `transcript.md`, `meeting.json`, and `people.json` forever.
    func purgeExpiredAudio(keepDays: Int, now: Date = Date()) {
        guard keepDays > 0 else { return }
        let cutoff = now.addingTimeInterval(-Double(keepDays) * 86_400)
        for var meeting in listMeetings() {
            guard meeting.startedAt < cutoff,
                  let filename = meeting.audioFilename,
                  meeting.status == .ready
            else { continue }
            let url = audioURL(for: meeting.id, filename: filename)
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
            meeting.audioFilename = nil
            try? saveMeeting(meeting)
        }
    }
}

/// Pure AVFoundation audio reading, channel splitting, and 32 kbps M4A chunk encoding (zero `ffmpeg` dependency).
enum MeetingAudioCodec {
    enum ChannelMode: Sendable {
        case left
        case right
        case monoMix
    }

    struct DecodedAudio: Sendable {
        let left: [Float]
        let right: [Float]
        let isStereo: Bool
        let sampleRate: Int

        var durationSeconds: Double {
            let count = max(left.count, right.count)
            return Double(count) / Double(max(1, sampleRate))
        }

        func channel(_ mode: ChannelMode) -> [Float] {
            switch mode {
            case .left:
                return left
            case .right:
                return isStereo ? right : left
            case .monoMix:
                guard isStereo, right.count == left.count else { return left }
                return zip(left, right).map { 0.5 * ($0 + $1) }
            }
        }
    }

    /// Reads any AVFoundation-supported audio file (`.m4a`, `.wav`, `.mp3`, `.caf`) into 16 kHz Float32 `[-1, 1]` channels.
    static func readAudio(at url: URL, targetSampleRate: Int = 16_000) async throws -> DecodedAudio {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw LabelError(message: "No audio track found in \(url.lastPathComponent).")
        }
        let descriptions = try await track.load(.formatDescriptions)
        let sourceChannels: Int = descriptions.first.flatMap { desc in
            CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee.mChannelsPerFrame
        }.map(Int.init) ?? 1
        let isStereo = sourceChannels >= 2
        let outputChannels = isStereo ? 2 : 1

        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: outputChannels,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else {
            throw LabelError(message: reader.error?.localizedDescription ?? "Could not read audio file.")
        }

        var left: [Float] = []
        var right: [Float] = []
        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let length = CMBlockBufferGetDataLength(blockBuffer)
            guard length > 0 else { continue }
            var data = Data(count: length)
            data.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress {
                    CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: base)
                }
            }
            data.withUnsafeBytes { raw in
                let floats = raw.bindMemory(to: Float.self)
                if isStereo {
                    let frames = floats.count / 2
                    left.reserveCapacity(left.count + frames)
                    right.reserveCapacity(right.count + frames)
                    for i in 0..<frames {
                        left.append(floats[i * 2])
                        right.append(floats[i * 2 + 1])
                    }
                } else {
                    left.append(contentsOf: floats)
                }
            }
        }
        if reader.status == .failed {
            throw LabelError(message: reader.error?.localizedDescription ?? "Audio decoding failed.")
        }
        return DecodedAudio(left: left, right: right, isStereo: isStereo, sampleRate: targetSampleRate)
    }

    /// Encodes a mono 16 kHz Float32 `[-1, 1]` buffer into a compact 32 kbps AAC `.m4a` Data payload.
    static func encodeM4A(samples: ArraySlice<Float>, sampleRate: Int = 16_000, bitRate: Int = 32_000) async throws -> Data {
        let tempURL = FileManager.default.temporaryDirectory.appending(path: "sj-chunk-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try await writeM4A(samples: samples, to: tempURL, sampleRate: sampleRate, bitRate: bitRate)
        return try Data(contentsOf: tempURL)
    }

    /// Writes a mono 16 kHz Float32 `[-1, 1]` buffer directly to a 32 kbps AAC `.m4a` file.
    static func writeM4A(samples: ArraySlice<Float>, to outputURL: URL, sampleRate: Int = 16_000, bitRate: Int = 32_000) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .m4a)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: bitRate,
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: outputSettings)
        input.expectsMediaDataInRealTime = false
        writer.add(input)

        guard writer.startWriting() else {
            throw LabelError(message: writer.error?.localizedDescription ?? "Failed starting M4A writer.")
        }
        writer.startSession(atSourceTime: .zero)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        guard let formatDesc else { throw LabelError(message: "Could not create audio format description.") }

        let array = Array(samples)
        let chunkFrames = 8_192
        var offset = 0
        while offset < array.count {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(5))
            }
            let count = min(chunkFrames, array.count - offset)
            let byteCount = count * MemoryLayout<Float>.size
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
            guard let blockBuffer else { throw LabelError(message: "Failed allocating audio block buffer.") }
            array.withUnsafeBufferPointer { buf in
                _ = CMBlockBufferReplaceDataBytes(
                    with: buf.baseAddress! + offset,
                    blockBuffer: blockBuffer,
                    offsetIntoDestination: 0,
                    dataLength: byteCount
                )
            }
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
                presentationTimeStamp: CMTime(value: CMTimeValue(offset), timescale: CMTimeScale(sampleRate)),
                decodeTimeStamp: .invalid
            )
            var sampleBuffer: CMSampleBuffer?
            CMSampleBufferCreate(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuffer,
                dataReady: true,
                makeDataReadyCallback: nil,
                refcon: nil,
                formatDescription: formatDesc,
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
            offset += count
        }

        input.markAsFinished()
        await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume() }
        }
        if writer.status != .completed {
            throw LabelError(message: writer.error?.localizedDescription ?? "M4A encoding did not complete.")
        }
    }

    /// Concatenates `[clipA, silence, clipB]` into a 32 kbps M4A for the Gray-Zone Pairwise Voxtral Gate.
    static func buildPairwiseProbeM4A(
        clipA: ArraySlice<Float>,
        clipB: ArraySlice<Float>,
        silenceSeconds: Double = 1.5,
        sampleRate: Int = 16_000
    ) async throws -> (data: Data, boundarySeconds: Double) {
        let silence = [Float](repeating: 0, count: Int(silenceSeconds * Double(sampleRate)))
        let combined = Array(clipA) + silence + Array(clipB)
        let boundary = Double(clipA.count) / Double(sampleRate) + silenceSeconds / 2.0
        let data = try await encodeM4A(samples: combined[...], sampleRate: sampleRate, bitRate: 32_000)
        return (data, boundary)
    }

    /// Returns true if peak amplitude stays below ~-36 dBFS (muted or silent channel).
    static func isSilent(_ samples: [Float]) -> Bool {
        let floor: Float = 0.015
        return !samples.contains { abs($0) > floor }
    }
}
