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
    @ObservationIgnored private(set) var micLevel: Float = 0
    @ObservationIgnored private(set) var systemLevel: Float = 0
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
    private var recorder: MeetingAudioRecorder?
    private var transitioning = false
    private let lockWatcher = LockWatcher()
    private var detector = MeetingDetector()
    private var processingMeetingIDs: [String] = []
    private(set) var reprocessingIDs: Set<String> = []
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
        resumeUnfinishedMeetings()

        guard detectTask == nil else { return }
        detectTask = Task { [weak self] in
            while !Task.isCancelled, let self {
                await self.tickDetector()
                let interval: Duration = self.isRecording ? .seconds(5) : .seconds(2)
                try? await Task.sleep(for: interval)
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

    private func tickDetector() async {
        guard !transitioning else { return }
        let autoDetect = Preferences.meetingsAutoDetectEnabled
        if !autoDetect && !isRecording {
            if activePrompt != nil {
                activePrompt = nil
                updatePillVisibility()
            }
            return
        }

        let snapshot = detector
        let locked = lockWatcher.isLocked
        let dictating = isDictatingProvider()
        let liveLevels = recorder?.currentLevels()
        let mic = liveLevels?.mic ?? micLevel
        let system = liveLevels?.system ?? systemLevel
        let probe: MeetingProbe
        if snapshot.probeScope == .levels || locked {
            probe = MeetingProbe(
                now: Date(),
                activeAudioApps: [],
                visibleWindows: [],
                ownPID: ProcessInfo.processInfo.processIdentifier,
                excludedBundleIDs: Set(Preferences.currentExcludedApps),
                mutedBundleIDs: Set(Preferences.currentMutedMeetingApps),
                isLocked: locked,
                isDictating: dictating,
                micLevel: mic,
                systemLevel: system
            )
        } else {
            probe = await Task.detached(priority: .background) {
                AudioProcessMonitor.probe(
                    scope: snapshot.probeScope,
                    excludedBundleIDs: Set(Preferences.currentExcludedApps),
                    mutedBundleIDs: Set(Preferences.currentMutedMeetingApps),
                    isLocked: locked, isDictating: dictating, micLevel: mic, systemLevel: system
                )
            }.value
        }
        guard !Task.isCancelled, !transitioning, snapshot == detector,
              locked == lockWatcher.isLocked, dictating == isDictatingProvider() else { return }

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
        guard !isRecording, !transitioning else { return }
        transitioning = true
        defer { transitioning = false }
        let recorder = MeetingAudioRecorder()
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
                guard let self, self.isRecording, self.activeMeetingID == folderID else { return }
                self.micLevel = levels.mic
                self.systemLevel = levels.system
                let wholeSeconds = floor(levels.elapsedSeconds)
                if wholeSeconds != self.recordingElapsed {
                    self.recordingElapsed = wholeSeconds
                }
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
            self.recorder = recorder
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
            recorder?.resume()
            isPaused = false
        } else {
            recorder?.pause()
            isPaused = true
        }
    }

    func stopRecordingAndProcess() async {
        await finishRecording(discard: false)
    }

    func cancelRecording() async {
        await finishRecording(discard: true)
    }

    private func finishRecording(discard: Bool) async {
        guard isRecording, let meetingID = activeMeetingID, let recorder else { return }
        transitioning = true
        defer { transitioning = false }
        self.recorder = nil
        isRecording = false
        isPaused = false
        showStillGoingPrompt = false
        recordingAppName = nil
        micLevel = 0
        systemLevel = 0
        detector.userStoppedRecording(at: Date())
        updatePillVisibility()

        if discard {
            await recorder.cancel()
            activeMeetingID = nil
            try? meetingStore.deleteMeeting(id: meetingID)
            reload()
            return
        }
        let stopResult = await recorder.stop()
        activeMeetingID = nil

        guard var record = meetingStore.loadMeeting(id: meetingID) else { return }
        record.endedAt = Date()
        switch stopResult {
        case .success(let info):
            record.durationSeconds = info.durationSeconds
            record.status = .pendingTranscription
            try? meetingStore.saveMeeting(record)
            updateMeeting(record)
            queueProcessing(meetingID: meetingID)
        case .failure(let error):
            record.status = .failed(stage: "record", message: error.message)
            try? meetingStore.saveMeeting(record)
            lastError = error.message
            updateMeeting(record)
        }
    }

    /// A recording made elsewhere (a voice memo, a call exported from another app) goes through the same pipeline.
    func importMeeting(from file: URL) async {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        lastError = nil
        let recordedAt = (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
        let id = meetingStore.uniqueFolderID(startedAt: recordedAt, appName: nil, title: MeetingRecord.importedTitle(file))
        let filename = MeetingRecord.importedAudioFilename(file)
        switch await meetingStore.importAudio(from: file, meetingID: id, filename: filename) {
        case .success(let duration):
            let record = MeetingRecord.imported(
                id: id, file: file, recordedAt: recordedAt, durationSeconds: duration,
                language: Preferences.currentMeetingsLanguage
            )
            do { try meetingStore.saveMeeting(record) } catch {
                try? meetingStore.deleteMeeting(id: id)
                lastError = error.localizedDescription
                return
            }
            reload()
            selectedMeetingID = id
            queueProcessing(meetingID: id)
        case .failure(let error):
            lastError = error.message
        }
    }

    /// Called synchronously on `applicationWillTerminate` so active audio is finalized cleanly on disk.
    func stopSyncForQuit() {
        detectTask?.cancel()
        detectTask = nil
        stopPlayback()
        guard isRecording, let meetingID = activeMeetingID, let recorder else { return }
        self.recorder = nil
        isRecording = false
        activeMeetingID = nil
        if let saved = recorder.stopSync(), var record = meetingStore.loadMeeting(id: meetingID) {
            record.endedAt = Date()
            record.durationSeconds = saved.durationSeconds
            record.status = .pendingTranscription
            try? meetingStore.saveMeeting(record)
        }
    }

    private func resumeUnfinishedMeetings() {
        for record in meetings where record.status.resumesAtLaunch && record.id != activeMeetingID {
            queueProcessing(meetingID: record.id)
        }
    }

    // MARK: Pipeline Queue

    func reprocess(_ id: String) {
        guard !processingMeetingIDs.contains(id), let record = meetingStore.loadMeeting(id: id),
              !record.status.resumesAtLaunch, let filename = record.audioFilename,
              FileManager.default.fileExists(atPath: meetingStore.audioURL(for: id, filename: filename).path)
        else { return }
        lastError = nil
        reprocessingIDs.insert(id)
        queueProcessing(meetingID: id)
    }

    func queueProcessing(meetingID: String) {
        guard !processingMeetingIDs.contains(meetingID) else { return }
        processingMeetingIDs.append(meetingID)
        guard processingMeetingIDs.count == 1 else { return }
        Task(priority: .background) {
            while let id = processingMeetingIDs.first {
                await processMeeting(id)
                reprocessingIDs.remove(id)
                processingMeetingIDs.removeFirst()
            }
        }
    }

    private func processMeeting(_ id: String) async {
        let fresh = reprocessingIDs.contains(id)
        guard let gateway = SpeechGateway.configured() else {
            if fresh {
                lastError = Preferences.currentLanguage("Connect AI in Settings → General.")
                return
            }
            if var record = meetingStore.loadMeeting(id: id) {
                record.status = .failed(stage: "auth", message: Preferences.currentLanguage("Connect AI in Settings → General."))
                try? meetingStore.saveMeeting(record)
                updateMeeting(record)
            }
            return
        }
        let pipeline = MeetingPipeline(meetingStore: meetingStore, journalStore: journalStore, gateway: gateway)
        if fresh {
            switch await pipeline.process(meetingID: id, dictationWords: Preferences.currentMeetingsWords, reprocess: true) {
            case .success(let record): updateMeeting(record)
            case .failure(let error): lastError = error.message
            }
        } else {
            _ = await pipeline.process(meetingID: id, dictationWords: Preferences.currentMeetingsWords) { [weak self] record in
                Task { @MainActor in self?.updateMeeting(record) }
            }
        }
        people = meetingStore.loadPeople()
    }

    private func updateMeeting(_ record: MeetingRecord) {
        if let index = meetings.firstIndex(where: { $0.id == record.id }) {
            meetings[index] = record
        }
    }

    private func forgetVoices(heardIn record: MeetingRecord) {
        changePeople { directory in
            record.speakers.reduce(directory) { people, slot in
                people.attributing(speakerID: slot.rawID, meetingID: record.id, embedding: nil, at: record.startedAt, to: nil, insteadOf: slot.personID)
            }
        }
    }

    // MARK: Meeting & People Editing

    @discardableResult
    private func saveChanges(_ record: MeetingRecord) -> Bool {
        do {
            try meetingStore.saveMeeting(record)
            updateMeeting(record)
            return true
        } catch {
            lastError = error.localizedDescription
            reload()
            return false
        }
    }

    func renameMeeting(id: String, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var record = meetingStore.loadMeeting(id: id) else { return }
        record.title = trimmed
        saveChanges(record)
    }

    func deleteMeeting(id: String) {
        if playingMeetingID == id { stopPlayback() }
        if let record = meetingStore.loadMeeting(id: id) { forgetVoices(heardIn: record) }
        try? meetingStore.deleteMeeting(id: id)
        reload()
    }

    func openMeetingFolder(id: String) {
        NSWorkspace.shared.open(meetingStore.meetingDir(id))
    }

    /// Assigns a meeting speaker to a saved Person: their voice moves from whoever held it before, and the name cascades everywhere.
    func assignSpeaker(meetingID: String, speakerID: String, toPerson personID: UUID) {
        guard let record = meetingStore.loadMeeting(id: meetingID),
              let slot = record.speaker(for: speakerID)
        else { return }

        changePeople {
            $0.attributing(
                speakerID: speakerID,
                meetingID: meetingID,
                embedding: slot.embedding,
                at: record.startedAt,
                to: personID,
                insteadOf: slot.personID
            )
        }
        guard let person = people.person(id: personID) else { return }
        guard saveChanges(record.assigning(speakerID: speakerID, personID: person.id, displayName: person.name)) else { return }

        if person.clipFilename == nil {
            keepVoiceClip(of: slot, in: record, for: person.id)
        }
    }

    /// Creates a new saved Person in `people.json` and immediately assigns this speaker to them.
    func createPersonAndAssign(meetingID: String, speakerID: String, name: String, role: String? = nil) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let person = Person(name: trimmed, role: role?.trimmingCharacters(in: .whitespacesAndNewlines))
        changePeople { $0.findByNameOrAlias(trimmed) == nil ? $0.upserting(person) : $0 }
        guard let saved = people.findByNameOrAlias(trimmed) else { return }
        assignSpeaker(meetingID: meetingID, speakerID: speakerID, toPerson: saved.id)
    }

    /// Assigns a one-off display name ("Just this meeting") without creating a saved Person.
    func assignSpeakerOneOff(meetingID: String, speakerID: String, name: String) {
        guard let record = meetingStore.loadMeeting(id: meetingID) else { return }
        changePeople {
            $0.attributing(
                speakerID: speakerID,
                meetingID: meetingID,
                embedding: nil,
                at: record.startedAt,
                to: nil,
                insteadOf: record.speaker(for: speakerID)?.personID
            )
        }
        let updated = record.assigning(speakerID: speakerID, personID: nil, displayName: name)
        saveChanges(updated)
    }

    func mergeSpeakers(meetingID: String, sourceSpeakerID: String, into targetSpeakerID: String) {
        guard let record = meetingStore.loadMeeting(id: meetingID) else { return }
        let updated = record.merging(sourceSpeakerID: sourceSpeakerID, into: targetSpeakerID)
        saveChanges(updated)
    }

    func editPerson(id: UUID, _ edit: (inout Person) -> Void) {
        changePeople { directory in
            guard var person = directory.person(id: id) else { return directory }
            edit(&person)
            return directory.upserting(person)
        }
    }

    func mergePeople(sourceID: UUID, into targetID: UUID) {
        guard let target = people.person(id: targetID) else { return }
        let source = people.person(id: sourceID)
        changePeople { $0.merging(sourceID: sourceID, into: targetID) }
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
        meetingStore.deleteClip(filename: people.person(id: id)?.clipFilename)
        editPerson(id: id) { $0.clipFilename = nil }
    }

    func deletePerson(id: UUID) {
        meetingStore.deleteClip(filename: people.person(id: id)?.clipFilename)
        changePeople { $0.removing(id: id) }
    }

    private func changePeople(_ change: (PeopleDirectory) -> PeopleDirectory) {
        switch meetingStore.updatePeople(change) {
        case .success(let updated): people = updated
        case .failure(let error): lastError = error.message
        }
    }

    private func keepVoiceClip(of slot: SpeakerSlot, in record: MeetingRecord, for personID: UUID) {
        let store = meetingStore
        Task { [weak self] in
            guard case .success(let clipFilename) = await store.saveVoiceClip(of: slot, in: record, for: personID) else { return }
            self?.editPerson(id: personID) { $0.clipFilename = clipFilename }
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

    /// Plays a speaker's voice samples back to back, so she can tell who it is before naming them.
    func toggleVoiceSamples(meeting: MeetingRecord, slot: SpeakerSlot) {
        if previewingSpeakerID == slot.rawID {
            stopPreview()
        } else {
            playVoiceSamples(meeting: meeting, slot: slot)
        }
    }

    func playVoiceSamples(meeting: MeetingRecord, slot: SpeakerSlot) {
        stopPreview()
        let samples = meeting.voiceSamples(of: slot.rawID)
        guard let filename = meeting.audioFilename, !samples.isEmpty,
              let samplePlayer = try? AVAudioPlayer(contentsOf: meetingStore.audioURL(for: meeting.id, filename: filename))
        else { return }
        if isPlaying {
            player?.pause()
            isPlaying = false
        }
        previewPlayer = samplePlayer
        previewingSpeakerID = slot.rawID

        previewStopTask = Task { [weak self] in
            for sample in samples {
                samplePlayer.currentTime = min(sample.lowerBound, max(0, samplePlayer.duration - 0.5))
                samplePlayer.play()
                try? await Task.sleep(for: .seconds(sample.upperBound - sample.lowerBound))
                guard !Task.isCancelled else { return }
                samplePlayer.pause()
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
            }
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
