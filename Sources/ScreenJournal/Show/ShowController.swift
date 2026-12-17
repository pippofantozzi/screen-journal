import AppKit
import JournalCore
import Observation
import os

/// Show & Tell: press the shortcut, talk, and hold ⇧ to mark the screen; press again and a prompt is on the clipboard,
/// her words in order with a screenshot of each thing she marked, ready to paste to a coding agent.
/// Each show is a folder on disk; nothing reaches the journal.
@MainActor
@Observable
final class ShowController {
    enum Phase: Equatable {
        case idle
        case recording
        case working
        /// One line for a moment, then gone.
        case notice(String)
    }

    /// Longer shows stop on their own: an agent reads minutes, not an afternoon.
    static let longest: TimeInterval = 5 * 60
    static let warningLead: TimeInterval = 30
    /// Shorter is a slip of the finger.
    static let shortest: TimeInterval = 0.6
    private static let openingFile = "opening.jpg"
    private nonisolated static let log = Logger(subsystem: "com.filippofantozzi.ScreenJournal", category: "show")

    private(set) var phase: Phase = .idle
    private(set) var elapsedSeconds: TimeInterval = 0
    /// How loud she is right now, 0–1.
    private(set) var level: Float = 0
    private(set) var frameCount = 0
    /// Newest first.
    private(set) var shows = ShowStore.all()
    /// False when another app already holds the shortcut.
    private(set) var shortcutWorks = false

    var isRecording: Bool { phase == .recording }
    var isNearLimit: Bool { elapsedSeconds >= Self.longest - Self.warningLead }

    /// True while dictation holds the microphone.
    @ObservationIgnored var isDictating: () -> Bool = { false }

    /// Marks made close together, shown on one frame.
    private struct Gesture {
        var marks: [Show.Mark]
        /// Seconds into what she said when the last mark was finished.
        var time: Double
        /// The screen right after the last mark, and the windows on it.
        var shot: Task<DisplayShot?, Never>
        var windows: [WindowInfo]
    }

    private struct Session {
        let startedAt: Date
        let folder: URL
        let app: String?
        let window: String?
        let place: String?
        let excluded: Set<String>
        var open: Gesture?
        var frames: [Task<Show.Frame?, Never>] = []
        /// What was in front when she started, for a show without marks.
        let opening: Task<Show.Frame?, Never>
    }

    @ObservationIgnored private var shortcut: GlobalHotKey?
    @ObservationIgnored private let microphone = Microphone()
    @ObservationIgnored private let overlay = ShowOverlay()
    @ObservationIgnored private var session: Session?
    @ObservationIgnored private var settle: Task<Void, Never>?
    @ObservationIgnored private var limit: Task<Void, Never>?
    @ObservationIgnored private var clock: Task<Void, Never>?
    @ObservationIgnored private var clearNotice: Task<Void, Never>?
    @ObservationIgnored private lazy var pill = PillPanel(
        takesClicks: { [unowned self] in isRecording }, content: ShowPill(controller: self)
    )

    func startShortcut() {
        let key = GlobalHotKey.show
        shortcut = GlobalHotKey(keyCode: key.keyCode, modifiers: key.modifiers) { [weak self] in self?.toggle() }
        shortcutWorks = shortcut != nil
    }

    func toggle() {
        switch phase {
        case .idle, .notice: Task { await start() }
        case .recording: Task { await finish() }
        case .working: break
        }
    }

    private func start() async {
        guard !isDictating() else { return }
        guard SpeechGateway.configured() != nil else { return notice(language("Connect AI in Settings → General.")) }
        guard SystemAccess.hasScreenAccess else { return notice(language("Allow Screen Recording in Settings → Show & Tell.")) }
        if !Microphone.wasAsked { _ = await Microphone.requestAccess() }
        guard Microphone.isAllowed else { return notice(language("Allow the microphone in Settings → Show & Tell.")) }
        guard phase != .recording, phase != .working else { return }
        let startedAt = Date()
        guard let folder = try? ShowStore.makeFolder(at: startedAt) else { return notice(language("Couldn't save. Try again.")) }
        let started = microphone.start(from: AudioInputs.preferred(savedUID: Preferences.currentDictationMicrophone)) { [weak self] level in
            Task { @MainActor in self?.level = level }
        }
        if case .failure = started {
            try? FileManager.default.removeItem(at: folder)
            return notice(language("No microphone."))
        }

        let front = ActivityReader.frontmost
        let windows = ActivityReader.windows()
        let excluded = Set(Preferences.currentExcludedApps)
        let frontWindow = windows.first { $0.layer == 0 && $0.bundleID == front?.bundleIdentifier }
        let inFront = frontWindow.map { CGPoint(x: $0.bounds.midX, y: $0.bounds.midY) } ?? ScreenSpace.windowServer(NSEvent.mouseLocation)
        session = Session(
            startedAt: startedAt, folder: folder, app: front?.localizedName, window: frontWindow?.title,
            place: front.flatMap { WindowContext.isTrusted ? WindowContext.place(of: $0.processIdentifier) : nil },
            excluded: excluded,
            opening: Task {
                let shot = try? await ScreenCapturer.capture(displayAt: inFront, excludingBundleIDs: excluded)
                return await Self.frame(index: 1, time: 0, marks: [], shot: shot, windows: windows, file: Self.openingFile, in: folder)
            }
        )
        clearNotice?.cancel()
        elapsedSeconds = 0
        frameCount = 0
        level = 0
        phase = .recording
        overlay.show(
            onBegin: { [weak self] in self?.settle?.cancel() },
            onMark: { [weak self] in self?.add($0) }
        )
        pill.show()
        Sounds.play(.start)
        limit = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.longest))
            if !Task.isCancelled { await self?.finish() }
        }
        clock = Task { [weak self] in
            while !Task.isCancelled, let self, self.phase == .recording {
                self.elapsedSeconds = self.microphone.seconds
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// The screen is caught the moment a mark is finished, while what she points at is surely still there.
    private func add(_ mark: Show.Mark) {
        guard isRecording, var session else { return }
        let excluded = session.excluded
        let center = CGPoint(x: mark.bounds.midX, y: mark.bounds.midY)
        let shot = Task { try? await ScreenCapturer.capture(displayAt: center, excludingBundleIDs: excluded) }
        session.open = Gesture(
            marks: (session.open?.marks ?? []) + [mark], time: microphone.seconds, shot: shot, windows: ActivityReader.windows()
        )
        self.session = session
        settle?.cancel()
        settle = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Show.markGap))
            if !Task.isCancelled { self?.closeGesture() }
        }
    }

    /// The marks so far become one numbered frame, written in the background while she goes on.
    private func closeGesture() {
        settle?.cancel()
        guard var session, let gesture = session.open else { return }
        let index = session.frames.count + 1
        let folder = session.folder
        session.open = nil
        session.frames.append(Task {
            await Self.frame(
                index: index, time: gesture.time, marks: gesture.marks, shot: await gesture.shot.value,
                windows: gesture.windows, file: "\(index).jpg", in: folder
            )
        })
        self.session = session
        frameCount = index
        overlay.settle(number: index)
    }

    /// One frame on disk: the shot cut down to the window she marked, her ink on it, and the text under the ink.
    private nonisolated static func frame(
        index: Int, time: Double, marks: [Show.Mark], shot: DisplayShot?, windows: [WindowInfo], file: String, in folder: URL
    ) async -> Show.Frame? {
        guard let shot else { return nil }
        let bounds = marks.reduce(CGRect.null) { $0.union($1.bounds) }
        let crop = Show.crop(around: marks.isEmpty ? nil : bounds, windows: windows, display: shot.bounds, ownBundleID: Bundle.main.bundleIdentifier)
        guard let plain = ShowInk.frame(of: shot, crop: crop, marks: []),
              let inked = marks.isEmpty ? plain : ShowInk.frame(of: shot, crop: crop, marks: marks)
        else { return nil }
        // Read before the ink covers it.
        let marked = marks.isEmpty ? [] : Show.markedText(await TextRecognizer.lines(in: plain), by: marks, in: crop)
        do {
            try ImageCodec.writeJPEG(inked, to: folder.appending(path: file))
        } catch {
            log.error("frame not written: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        return Show.Frame(index: index, time: time, file: file, marked: marked)
    }

    private func finish() async {
        guard isRecording, session != nil else { return }
        phase = .working
        closeGesture()
        stopWatching()
        let (wav, seconds, silent) = microphone.stop()
        guard let session else { return hide() }
        self.session = nil
        guard seconds >= Self.shortest else {
            try? FileManager.default.removeItem(at: session.folder)
            return hide()
        }
        Sounds.play(.working)
        var frames: [Show.Frame] = []
        for task in session.frames { if let frame = await task.value { frames.append(frame) } }
        let opening = await session.opening.value
        let hasMarks = !frames.isEmpty
        if !hasMarks, let opening {
            frames = [opening]
        } else {
            try? FileManager.default.removeItem(at: session.folder.appending(path: Self.openingFile))
        }
        var record = Show.Record(
            id: session.folder.lastPathComponent, startedAt: session.startedAt, duration: seconds,
            app: session.app, window: session.window, place: session.place, frames: frames, narration: silent ? [] : nil
        )
        guard !silent || hasMarks else {
            ShowStore.delete(record)
            return notice(language("Didn't hear anything. Check the microphone in Settings → Dictation."))
        }
        if !silent { ShowStore.keepAudio(wav, for: record) }
        ShowStore.save(record)
        shows = ShowStore.all()
        if !silent {
            guard let narration = await narration(of: wav) else { return }
            record.narration = narration
            ShowStore.save(record)
            ShowStore.dropAudio(for: record)
            shows = ShowStore.all()
        }
        deliver(record)
    }

    /// Her words with their times, or nil after telling her why not; the recording stays for a retry.
    private func narration(of wav: Data) async -> [TranscriptSegment]? {
        guard let gateway = SpeechGateway.configured() else {
            notice(language("Connect AI in Settings → General."))
            return nil
        }
        let narration = await ShowNarration.sentences(
            of: wav, words: Preferences.currentDictationWords, language: Preferences.currentDictationLanguage, through: gateway
        )
        switch narration {
        case .success(let sentences): return sentences
        case .failure(let error):
            Self.log.error("transcription failed: \(error.message, privacy: .public)")
            notice(error.reason(in: language) + " " + language("Retry in Settings → Show & Tell."), for: 6)
            return nil
        }
    }

    private func deliver(_ record: Show.Record) {
        copy(record)
        Sounds.play(.done)
        notice(language("Copied — press ⌘V."), for: 3.5)
    }

    func copy(_ record: Show.Record) {
        Clipboard.write(Show.prompt(record, folder: ShowStore.folder(of: record.id).path))
    }

    /// A show whose words never arrived, transcribed now from its kept recording.
    func retry(_ record: Show.Record) {
        guard phase != .recording, phase != .working, let wav = ShowStore.audio(for: record) else { return }
        clearNotice?.cancel()
        phase = .working
        pill.show()
        Sounds.play(.working)
        Task {
            guard let narration = await narration(of: wav) else { return }
            var record = record
            record.narration = narration
            ShowStore.save(record)
            ShowStore.dropAudio(for: record)
            shows = ShowStore.all()
            deliver(record)
        }
    }

    func delete(_ record: Show.Record) {
        ShowStore.delete(record)
        shows = ShowStore.all()
    }

    func reveal(_ record: Show.Record) {
        NSWorkspace.shared.activateFileViewerSelecting([ShowStore.folder(of: record.id)])
    }

    /// Drops the show being recorded; nothing is sent or kept.
    func cancel() {
        guard isRecording else { return }
        stopWatching()
        _ = microphone.stop()
        if let session {
            session.opening.cancel()
            let folder = session.folder
            let pending = session.frames + [session.opening]
            Task {
                for task in pending { _ = await task.value }
                try? FileManager.default.removeItem(at: folder)
            }
        }
        session = nil
        hide()
    }

    private func stopWatching() {
        settle?.cancel()
        limit?.cancel()
        clock?.cancel()
        overlay.hide()
    }

    private func notice(_ message: String, for seconds: Double = 2.5) {
        phase = .notice(message)
        pill.show()
        clearNotice?.cancel()
        clearNotice = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.hide() }
        }
    }

    /// Read when a message shows, so it follows the language she picked.
    private var language: Language { Preferences.currentLanguage }

    private func hide() {
        phase = .idle
        pill.hide()
    }

}
