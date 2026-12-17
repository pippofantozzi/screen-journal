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
            let audio = try await MeetingAudio.open(audioURL(for: record.id, filename: audioFilename))
            let track = audio.track(record.isStereoDualTrack ? .right : .monoMix)
            let samples = try track.read(seconds: range)
            guard samples.count > track.sampleRate else {
                return .failure(LabelError(message: "Too little audio of this speaker to keep."))
            }
            try MeetingAudioCodec.writeM4A(samples: samples[...], to: clipURL(filename: clipFilename), sampleRate: track.sampleRate)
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

    private func meetingIDs() -> [String] {
        let names = try? FileManager.default.contentsOfDirectory(atPath: meetingsDir.path)
        return (names ?? []).filter { !$0.hasPrefix(".") }
    }

    func listMeetings() -> [MeetingRecord] {
        meetingIDs().compactMap(loadMeeting).sorted { $0.startedAt > $1.startedAt }
    }

    func loadMeeting(id: String) -> MeetingRecord? {
        guard let data = try? Data(contentsOf: jsonURL(for: id)) else { return nil }
        return try? MeetingRecord.decode(from: data)
    }

    private func saveRecord(_ record: MeetingRecord) throws {
        let dir = meetingDir(record.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let jsonData = try record.encode(timeZone: timeZone)
        try jsonData.write(to: jsonURL(for: record.id), options: .atomic)
    }

    func saveMeeting(_ record: MeetingRecord) throws {
        try saveRecord(record)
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

    /// Copies a recording into a new meeting folder and returns its length; nothing is left behind if it has no audio.
    func importAudio(from source: URL, meetingID: String, filename: String) async -> Result<TimeInterval, LabelError> {
        let destination = audioURL(for: meetingID, filename: filename)
        do {
            try FileManager.default.createDirectory(at: meetingDir(meetingID), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: destination)
            let audio = try await MeetingAudio.open(destination)
            return .success(Double(audio.sampleCount) / Double(MeetingAudio.rate))
        } catch {
            try? deleteMeeting(id: meetingID)
            return .failure((error as? LabelError) ?? LabelError(message: error.localizedDescription))
        }
    }

    func deleteMeeting(id: String) throws {
        let dir = meetingDir(id)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    private struct Metadata: Decodable {
        let id: String
        let title: String
        let startedAt: Date
        let durationSeconds: TimeInterval
        let status: MeetingStatus
        let audioFilename: String?
    }

    private func readyMeetings() -> [Metadata] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return meetingIDs().compactMap { id in
            guard let data = try? Data(contentsOf: jsonURL(for: id)),
                  let entry = try? decoder.decode(Metadata.self, from: data),
                  entry.id == id, entry.status == .ready else { return nil }
            return entry
        }
    }

    func meetings(onDay day: String) -> [DayDigest.MeetingLink] {
        readyMeetings()
            .filter { DayStamp($0.startedAt, in: timeZone).string == day }
            .sorted { $0.startedAt > $1.startedAt }
            .map { DayDigest.MeetingLink(id: $0.id, title: $0.title, startedAt: $0.startedAt, durationSeconds: $0.durationSeconds) }
    }

    /// Removes `audio.m4a` older than `keepDays`, while keeping `notes.md`, `transcript.md`, `meeting.json`, and `people.json` forever.
    func purgeExpiredAudio(keepDays: Int, now: Date = Date()) async {
        guard keepDays > 0 else { return }
        let cutoff = now.addingTimeInterval(-Double(keepDays) * 86_400)
        for entry in readyMeetings() where entry.startedAt < cutoff && entry.audioFilename != nil {
            await removeExpiredAudio(id: entry.id, before: cutoff)
        }
    }

    // Recheck and commit one change at a time alongside edits from the Meetings window.
    @MainActor
    private func removeExpiredAudio(id: String, before cutoff: Date) {
        guard var meeting = loadMeeting(id: id), meeting.id == id,
              meeting.startedAt < cutoff, meeting.status == .ready,
              let filename = meeting.audioFilename else { return }
        let url = audioURL(for: id, filename: filename)
        if FileManager.default.fileExists(atPath: url.path) {
            do { try FileManager.default.removeItem(at: url) } catch { return }
        }
        meeting.audioFilename = nil
        try? saveRecord(meeting)
    }
}
