import AppKit
import AVFoundation
import Foundation
import JournalCore
import Observation

/// Central @MainActor controller for live meeting detection, dual-track recording, pipeline processing, playback, and People memory.
@MainActor
@Observable
final class MeetingController: NSObject, AVAudioPlayerDelegate {
    private(set) var meetings: [MeetingRecord] = []
    private(set) var people: PeopleDirectory = PeopleDirectory()
    var selectedMeetingID: String?

    // Live recording state
    private(set) var isRecording = false
    private(set) var isPaused = false
    private(set) var activeMeetingID: String?
    private(set) var recordingAppName: String?
    private(set) var recordingElapsed: TimeInterval = 0
    private(set) var micLevel: Float = 0
    private(set) var systemLevel: Float = 0
    private(set) var lastError: String?

    // Prompt pill state
    private(set) var activePrompt: DetectedMeeting?
    private(set) var showStillGoingPrompt = false

    // Audio playback state
    private(set) var playingMeetingID: String?
    private(set) var isPlaying = false
    private(set) var playbackTime: TimeInterval = 0
    private(set) var playbackDuration: TimeInterval = 0
    private(set) var previewingSpeakerID: String?

    let meetingStore: MeetingStore
    let journalStore: JournalStore
    private let recorder = MeetingAudioRecorder()
    private let lockWatcher = LockWatcher()
    private var detector = MeetingDetector()
    private var detectTask: Task<Void, Never>?
    private var playbackTask: Task<Void, Never>?
    private var previewStopTask: Task<Void, Never>?
    private var player: AVAudioPlayer?
    private var previewPlayer: AVAudioPlayer?
    private var promptPanel: MeetingPromptPillPanel?
    private var isDictatingProvider: () -> Bool = { false }
    private var onOpenMeetings: () -> Void = {}

    init(journalStore: JournalStore = .default) {
        self.journalStore = journalStore
        self.meetingStore = MeetingStore(root: journalStore.root)
        super.init()
        reload()
    }

    var selectedMeeting: MeetingRecord? {
        guard let selectedMeetingID else { return meetings.first }
        return meetings.first { $0.id == selectedMeetingID } ?? meetings.first
    }

    var recordingClockText: String {
        DictationClock.format(recordingElapsed)
    }

    func start(
        isDictating: @escaping () -> Bool,
        onOpenMeetings: @escaping () -> Void
    ) {
        self.isDictatingProvider = isDictating
        self.onOpenMeetings = onOpenMeetings
        if promptPanel == nil {
            promptPanel = MeetingPromptPillPanel(controller: self)
        }
        reload()
        recoverInterruptedRecordings()

        guard detectTask == nil else { return }
        detectTask = Task { [weak self] in
            while !Task.isCancelled, let self {
                self.tickDetector()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func reload() {
        meetings = meetingStore.listMeetings()
        people = meetingStore.loadPeople()
        if selectedMeetingID == nil || !meetings.contains(where: { $0.id == selectedMeetingID }) {
            selectedMeetingID = meetings.first?.id
        }
    }

    // MARK: Detector & Prompt Actions

    private func tickDetector() {
        let autoDetect = Preferences.meetingsAutoDetectEnabled
        if !autoDetect && !isRecording {
            if activePrompt != nil {
                activePrompt = nil
                updatePillVisibility()
            }
            return
        }

        let probe = AudioProcessMonitor.probe(
            excludedBundleIDs: Set(Preferences.currentExcludedApps),
            mutedBundleIDs: Set(Preferences.currentMutedMeetingApps),
            isLocked: lockWatcher.isLocked,
            isDictating: isDictatingProvider(),
            micLevel: micLevel,
            systemLevel: systemLevel
        )

        switch detector.tick(probe) {
        case .none:
            break
        case .showPrompt(let detected):
            guard autoDetect, !isRecording else { break }
            activePrompt = detected
            showStillGoingPrompt = false
            updatePillVisibility()
        case .dismissPrompt:
            activePrompt = nil
            updatePillVisibility()
        case .askStillGoing:
            guard isRecording else { break }
            showStillGoingPrompt = true
            updatePillVisibility()
        case .stopRecording:
            showStillGoingPrompt = false
            Task { await stopRecordingAndProcess() }
        }
    }

    func acceptDetectedPrompt() {
        guard let prompt = activePrompt else { return }
        activePrompt = nil
        updatePillVisibility()
        Task {
            await startRecording(
                manual: false,
                appName: prompt.appName,
                bundleID: prompt.bundleID,
                windowTitle: prompt.windowTitle
            )
        }
    }

    func dismissPrompt() {
        detector.userDismissedPrompt(at: Date())
        activePrompt = nil
        updatePillVisibility()
    }

    func muteDetectedApp() {
        guard let prompt = activePrompt else { return }
        var muted = Preferences.currentMutedMeetingApps
        if !muted.contains(prompt.bundleID) {
            muted.append(prompt.bundleID)
            UserDefaults.standard.set(muted, forKey: Preferences.meetingsMutedApps)
        }
        dismissPrompt()
    }

    func unmuteApp(bundleID: String) {
        let filtered = Preferences.currentMutedMeetingApps.filter { $0 != bundleID }
        UserDefaults.standard.set(filtered, forKey: Preferences.meetingsMutedApps)
    }

    func confirmStillGoing() {
        detector.userConfirmedStillGoing(at: Date())
        showStillGoingPrompt = false
        updatePillVisibility()
    }

    func openMeetingsWindow() {
        onOpenMeetings()
    }

    // MARK: Recording Lifecycle

    func startManualRecording() {
        guard !isRecording else { return }
        activePrompt = nil
        showStillGoingPrompt = false
        updatePillVisibility()
        Task {
            await startRecording(manual: true, appName: nil, bundleID: nil, windowTitle: nil)
        }
    }

    private func startRecording(
        manual: Bool,
        appName: String?,
        bundleID: String?,
        windowTitle: String?
    ) async {
        guard !isRecording else { return }
        lastError = nil

        if !Microphone.isAllowed {
            let granted = await Microphone.requestAccess()
            guard granted else {
                lastError = Preferences.currentLanguage("Allow the microphone in Settings → Dictation.")
                return
            }
        }

        let startedAt = Date()
        let defaultTitle = appName ?? Preferences.currentLanguage("Meetings")
        let folderID = meetingStore.uniqueFolderID(startedAt: startedAt, appName: appName, title: windowTitle ?? appName)
        let audioURL = meetingStore.audioURL(for: folderID, filename: "audio.m4a")

        let micUID = Preferences.currentMeetingsMicrophone
        let startResult = await recorder.start(
            to: audioURL,
            micDeviceUID: micUID,
            excludedBundleIDs: Set(Preferences.currentExcludedApps)
        ) { [weak self] levels in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.micLevel = levels.mic
                self.systemLevel = levels.system
                self.recordingElapsed = levels.elapsedSeconds
            }
        }

        switch startResult {
        case .success(let hasSystemAudio):
            let record = MeetingRecord(
                id: folderID,
                title: defaultTitle,
                startedAt: startedAt,
                appName: appName,
                bundleID: bundleID,
                windowTitle: windowTitle,
                language: Preferences.currentMeetingsLanguage,
                audioFilename: "audio.m4a",
                isStereoDualTrack: hasSystemAudio,
                status: .recording
            )
            try? meetingStore.saveMeeting(record)
            isRecording = true
            isPaused = false
            activeMeetingID = folderID
            recordingAppName = appName
            recordingElapsed = 0
            selectedMeetingID = folderID
            detector.userStartedRecording(manual: manual, bundleID: bundleID, at: startedAt)
            reload()
            updatePillVisibility()
        case .failure(let error):
            lastError = error.message
        }
    }

    func togglePauseRecording() {
        guard isRecording else { return }
        if isPaused {
            recorder.resume()
            isPaused = false
        } else {
            recorder.pause()
            isPaused = true
        }
    }

    func stopRecordingAndProcess() async {
        guard isRecording, let meetingID = activeMeetingID else { return }
        isRecording = false
        isPaused = false
        showStillGoingPrompt = false
        recordingAppName = nil
        micLevel = 0
        systemLevel = 0
        detector.userStoppedRecording(at: Date())
        updatePillVisibility()

        let stopResult = await recorder.stop()
        activeMeetingID = nil

        guard var record = meetingStore.loadMeeting(id: meetingID) else { return }
        record.endedAt = Date()
        switch stopResult {
        case .success(let info):
            record.durationSeconds = info.durationSeconds
            record.status = .pendingTranscription
            try? meetingStore.saveMeeting(record)
            reload()
            queueProcessing(meetingID: meetingID)
        case .failure(let error):
            record.status = .failed(stage: "record", message: error.message)
            try? meetingStore.saveMeeting(record)
            lastError = error.message
            reload()
        }
    }

    func cancelRecording() async {
        guard isRecording, let meetingID = activeMeetingID else { return }
        isRecording = false
        isPaused = false
        showStillGoingPrompt = false
        activeMeetingID = nil
        recordingAppName = nil
        micLevel = 0
        systemLevel = 0
        detector.userStoppedRecording(at: Date())
        updatePillVisibility()

        await recorder.cancel()
        try? meetingStore.deleteMeeting(id: meetingID)
        reload()
    }

    /// Called synchronously on `applicationWillTerminate` so active audio is finalized cleanly on disk.
    func stopSyncForQuit() {
        detectTask?.cancel()
        detectTask = nil
        stopPlayback()
        guard isRecording, let meetingID = activeMeetingID else { return }
        isRecording = false
        activeMeetingID = nil
        if let saved = recorder.stopSync(), var record = meetingStore.loadMeeting(id: meetingID) {
            record.endedAt = Date()
            record.durationSeconds = saved.durationSeconds
            record.status = .pendingTranscription
            try? meetingStore.saveMeeting(record)
        }
    }

    private func recoverInterruptedRecordings() {
        for var record in meetings where record.status == .recording || record.status == .pendingTranscription {
            guard let audioFilename = record.audioFilename,
                  FileManager.default.fileExists(atPath: meetingStore.audioURL(for: record.id, filename: audioFilename).path)
            else { continue }
            if record.status == .recording {
                record.status = .pendingTranscription
                record.endedAt = record.endedAt ?? Date()
                try? meetingStore.saveMeeting(record)
            }
            queueProcessing(meetingID: record.id)
        }
    }

    // MARK: Pipeline Queue

    func queueProcessing(meetingID: String) {
        guard let gateway = SpeechGateway.configured() else {
            if var record = meetingStore.loadMeeting(id: meetingID) {
                record.status = .failed(stage: "auth", message: Preferences.currentLanguage("Connect AI in Settings → General."))
                try? meetingStore.saveMeeting(record)
                reload()
            }
            return
        }
        let words = Preferences.currentMeetingsWords
        let pipeline = MeetingPipeline(meetingStore: meetingStore, journalStore: journalStore, gateway: gateway)
        let notifyReload: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.reload() }
        }
        Task.detached(priority: .utility) {
            _ = await pipeline.process(meetingID: meetingID, dictationWords: words) { _ in
                notifyReload()
            }
            notifyReload()
        }
    }

    /// Re-transcribes and re-analyzes a meeting with an explicit language override.
    func retranscribe(meetingID: String, language: DictationLanguage) {
        guard var record = meetingStore.loadMeeting(id: meetingID), record.audioFilename != nil else { return }
        record.language = language
        record.segments = []
        record.speakers = []
        record.analysis = nil
        record.status = .pendingTranscription
        try? meetingStore.saveMeeting(record)
        reload()
        queueProcessing(meetingID: meetingID)
    }

    func reanalyze(meetingID: String, customPrompt: String?) {
        guard let gateway = SpeechGateway.configured() else {
            lastError = Preferences.currentLanguage("Connect AI in Settings → General.")
            return
        }
        let pipeline = MeetingPipeline(meetingStore: meetingStore, journalStore: journalStore, gateway: gateway)
        let notifyReload: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.reload() }
        }
        Task.detached(priority: .utility) {
            _ = await pipeline.reanalyze(meetingID: meetingID, customPrompt: customPrompt) { _ in
                notifyReload()
            }
            notifyReload()
        }
    }

    // MARK: Meeting & People Editing

    func renameMeeting(id: String, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var record = meetingStore.loadMeeting(id: id) else { return }
        record.title = trimmed
        try? meetingStore.saveMeeting(record)
        reload()
    }

    func deleteMeeting(id: String) {
        if playingMeetingID == id { stopPlayback() }
        try? meetingStore.deleteMeeting(id: id)
        reload()
    }

    func openMeetingFolder(id: String) {
        NSWorkspace.shared.open(meetingStore.meetingDir(id))
    }

    /// Assigns a meeting speaker to an existing saved Person, updates their voice centroid + clip, and cascades names everywhere.
    func assignSpeaker(meetingID: String, speakerID: String, toPerson personID: UUID) {
        guard let record = meetingStore.loadMeeting(id: meetingID),
              let slot = record.speaker(for: speakerID),
              var person = people.person(id: personID)
        else { return }

        if let embedding = slot.embedding {
            person = person.updatingEmbedding(embedding, metAt: record.startedAt, incrementMeeting: true)
        } else {
            person.lastMetAt = max(person.lastMetAt ?? .distantPast, record.startedAt)
            person.meetingCount += 1
        }
        people = people.upserting(person)
        let updatedRecord = record.assigning(speakerID: speakerID, personID: person.id, displayName: person.name)
        try? meetingStore.savePeople(people)
        try? meetingStore.saveMeeting(updatedRecord)
        reload()

        if person.clipFilename == nil {
            extractAndSaveClipAsync(for: person.id, from: record, slot: slot)
        }
    }

    /// Creates a new saved Person in `people.json` and immediately assigns this speaker to them.
    func createPersonAndAssign(meetingID: String, speakerID: String, name: String, role: String? = nil) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let existing = people.findByNameOrAlias(trimmed) {
            assignSpeaker(meetingID: meetingID, speakerID: speakerID, toPerson: existing.id)
            return
        }
        let person = Person(name: trimmed, role: role?.trimmingCharacters(in: .whitespacesAndNewlines))
        people = people.upserting(person)
        try? meetingStore.savePeople(people)
        assignSpeaker(meetingID: meetingID, speakerID: speakerID, toPerson: person.id)
    }

    /// Assigns a one-off display name ("Just this meeting") without creating a saved Person.
    func assignSpeakerOneOff(meetingID: String, speakerID: String, name: String) {
        guard let record = meetingStore.loadMeeting(id: meetingID) else { return }
        let updated = record.assigning(speakerID: speakerID, personID: nil, displayName: name)
        try? meetingStore.saveMeeting(updated)
        reload()
    }

    func mergeSpeakers(meetingID: String, sourceSpeakerID: String, into targetSpeakerID: String) {
        guard let record = meetingStore.loadMeeting(id: meetingID) else { return }
        let updated = record.merging(sourceSpeakerID: sourceSpeakerID, into: targetSpeakerID)
        try? meetingStore.saveMeeting(updated)
        reload()
    }

    func updatePerson(_ person: Person) {
        people = people.upserting(person)
        try? meetingStore.savePeople(people)
        reload()
    }

    func mergePeople(sourceID: UUID, into targetID: UUID) {
        guard let target = people.person(id: targetID) else { return }
        let source = people.person(id: sourceID)
        people = people.merging(sourceID: sourceID, into: targetID)
        try? meetingStore.savePeople(people)
        // Re-point any meetings referencing sourceID to targetID.
        for record in meetings {
            var updated = record
            var changed = false
            for slot in record.speakers where slot.personID == sourceID {
                updated = updated.assigning(speakerID: slot.rawID, personID: targetID, displayName: target.name)
                changed = true
            }
            if changed { try? meetingStore.saveMeeting(updated) }
        }
        if let oldClip = source?.clipFilename, people.person(id: targetID)?.clipFilename != oldClip {
            meetingStore.deleteClip(filename: oldClip)
        }
        reload()
    }

    func deletePersonClip(id: UUID) {
        guard var person = people.person(id: id) else { return }
        meetingStore.deleteClip(filename: person.clipFilename)
        person.clipFilename = nil
        updatePerson(person)
    }

    func deletePerson(id: UUID) {
        if let clip = people.person(id: id)?.clipFilename {
            meetingStore.deleteClip(filename: clip)
        }
        people = people.removing(id: id)
        try? meetingStore.savePeople(people)
        reload()
    }

    private func extractAndSaveClipAsync(for personID: UUID, from record: MeetingRecord, slot: SpeakerSlot) {
        guard let audioFilename = record.audioFilename,
              let pStart = slot.previewStart
        else { return }
        let audioURL = meetingStore.audioURL(for: record.id, filename: audioFilename)
        let clipFilename = "\(personID.uuidString).m4a"
        let clipURL = meetingStore.clipURL(filename: clipFilename)
        let isStereo = record.isStereoDualTrack
        let store = meetingStore

        Task.detached(priority: .utility) { [weak self] in
            guard let decoded = try? await MeetingAudioCodec.readAudio(at: audioURL) else { return }
            let track = isStereo && decoded.isStereo ? decoded.right : decoded.channel(.monoMix)
            let a = max(0, Int(pStart * Double(decoded.sampleRate)))
            let b = min(track.count, Int((pStart + 10.0) * Double(decoded.sampleRate)))
            guard b - a > decoded.sampleRate else { return }
            guard (try? await MeetingAudioCodec.writeM4A(samples: track[a..<b], to: clipURL, sampleRate: decoded.sampleRate)) != nil else { return }
            await MainActor.run { [weak self] in
                guard let self, var person = self.people.person(id: personID) else { return }
                person.clipFilename = clipFilename
                self.people = self.people.upserting(person)
                try? store.savePeople(self.people)
            }
        }
    }

    // MARK: Audio Playback & 4s Voice Preview

    func togglePlay(meeting: MeetingRecord) {
        if playingMeetingID == meeting.id, let player {
            if player.isPlaying {
                player.pause()
                isPlaying = false
            } else {
                player.play()
                isPlaying = true
                startPlaybackTimer()
            }
            return
        }
        seek(meeting: meeting, to: 0, autoPlay: true)
    }

    func seek(meeting: MeetingRecord, to seconds: TimeInterval, autoPlay: Bool = true) {
        guard let filename = meeting.audioFilename else { return }
        let url = meetingStore.audioURL(for: meeting.id, filename: filename)
        guard FileManager.default.fileExists(atPath: url.path) else { return }

        stopPreview()
        if playingMeetingID != meeting.id || player == nil {
            stopPlayback()
            guard let newPlayer = try? AVAudioPlayer(contentsOf: url) else { return }
            newPlayer.delegate = self
            newPlayer.prepareToPlay()
            player = newPlayer
            playingMeetingID = meeting.id
            playbackDuration = newPlayer.duration
        }
        guard let player else { return }
        player.currentTime = max(0, min(seconds, player.duration))
        playbackTime = player.currentTime
        if autoPlay {
            player.play()
            isPlaying = true
            startPlaybackTimer()
        }
    }

    func stopPlayback() {
        playbackTask?.cancel()
        playbackTask = nil
        player?.stop()
        player = nil
        playingMeetingID = nil
        isPlaying = false
        playbackTime = 0
        playbackDuration = 0
    }

    /// Plays a 4-second snippet of a speaker from the meeting audio so the user can recognize their voice instantly.
    func toggleSpeakerPreview(meeting: MeetingRecord, slot: SpeakerSlot) {
        if previewingSpeakerID == slot.rawID {
            stopPreview()
            return
        }
        stopPreview()
        if isPlaying {
            player?.pause()
            isPlaying = false
        }

        guard let filename = meeting.audioFilename else { return }
        let url = meetingStore.audioURL(for: meeting.id, filename: filename)
        guard let start = slot.previewStart ?? meeting.segments.first(where: { $0.speakerID == slot.rawID })?.start,
              let newPreview = try? AVAudioPlayer(contentsOf: url)
        else { return }
        let span = max(1.5, min(4.5, (slot.previewEnd ?? (start + 4.0)) - start))
        newPreview.currentTime = max(0, min(start, newPreview.duration - 0.5))
        newPreview.play()
        previewPlayer = newPreview
        previewingSpeakerID = slot.rawID

        previewStopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(span))
            guard !Task.isCancelled else { return }
            self?.stopPreview()
        }
    }

    func playPersonClip(_ person: Person) {
        guard let filename = person.clipFilename else { return }
        let url = meetingStore.clipURL(filename: filename)
        stopPreview()
        guard let newPreview = try? AVAudioPlayer(contentsOf: url) else { return }
        newPreview.play()
        previewPlayer = newPreview
        previewingSpeakerID = person.id.uuidString
        previewStopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(min(5.0, newPreview.duration)))
            guard !Task.isCancelled else { return }
            self?.stopPreview()
        }
    }

    func stopPreview() {
        previewStopTask?.cancel()
        previewStopTask = nil
        previewPlayer?.stop()
        previewPlayer = nil
        previewingSpeakerID = nil
    }

    private func startPlaybackTimer() {
        playbackTask?.cancel()
        playbackTask = Task { [weak self] in
            while !Task.isCancelled, let self, let player = self.player, player.isPlaying {
                self.playbackTime = player.currentTime
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isPlaying = false
            self.playbackTime = 0
            self.playbackTask?.cancel()
        }
    }

    private func updatePillVisibility() {
        if activePrompt != nil || showStillGoingPrompt {
            promptPanel?.show()
        } else {
            promptPanel?.hide()
        }
    }
}
