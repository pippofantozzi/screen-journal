import AppKit
import Foundation
import JournalCore

/// The capture loop: every tick, decide whether to look, then keep only what changed.
@MainActor
final class Recorder {
    /// What was last recorded on one display, so the next record only adds what's new.
    struct DisplayMemory {
        var signature: FrameSignature
        /// The title the visit is filed under: a chat app's window title plus the open chat's name.
        var title: String?
        /// Lines already on record during this visit to the window.
        var seen: Set<String>
        var day: String
        var image: String
        var imageAt: Date
    }

    enum TickOutcome {
        case captured(kept: Int)
        case skipped(SkipReason)
        case noScreenAccess
        case failed(Error)
    }

    private let store: JournalStore
    private let worker: JournalWorker
    private let lock = LockWatcher()
    private let ownBundleID = Bundle.main.bundleIdentifier
    private var open: [Int: FrameRecord] = [:]
    private var memory: [Int: DisplayMemory] = [:]
    /// Displays whose window changed during last tick's capture and were skipped for it.
    private var unsettled: Set<Int> = []
    private var lastGate: CaptureGate?

    init(store: JournalStore, worker: JournalWorker) {
        self.store = store
        self.worker = worker
    }

    /// The open record on the display holding the frontmost app.
    var focusedFrame: FrameRecord? { open.values.first(where: \.focused) }

    func tick(policy: CapturePolicy, isPaused: Bool) async -> TickOutcome {
        let now = Date()
        let frontmost = ActivityReader.frontmost
        var conditions = CaptureConditions(
            isPaused: isPaused, isLocked: lock.isLocked, idleSeconds: ActivityReader.idleSeconds,
            frontmostBundleID: frontmost?.bundleIdentifier, frontmostWindowTitle: nil
        )
        let windows = policy.gate(conditions) == .capture ? ActivityReader.windows() : []
        let frontWindow = windows.first { $0.bundleID == frontmost?.bundleIdentifier && $0.layer == 0 }
        conditions.frontmostWindowTitle = frontWindow?.title
        let gate = policy.gate(conditions)
        logTransition(to: gate, at: now, app: frontmost?.localizedName)

        if case .skip(let reason) = gate {
            await closeAll(at: now)
            return .skipped(reason)
        }
        guard SystemAccess.hasScreenAccess else {
            await closeAll(at: now)
            return .noScreenAccess
        }

        do {
            let shots = try await ScreenCapturer.captureAll(excludingBundleIDs: policy.excludedBundleIDs)
            for gone in Set(open.keys).subtracting(shots.map(\.index)) { await close(display: gone, at: now) }
            let focusedDisplay = frontWindow.flatMap { w in
                shots.first { $0.bounds.contains(CGPoint(x: w.bounds.midX, y: w.bounds.midY)) }?.index
            } ?? 1
            let frontmostAfter = ActivityReader.frontmost
            let windowsAfter = ActivityReader.windows()
            let today = store.day(of: now)
            var kept = 0
            for shot in shots {
                let focused = shot.index == focusedDisplay
                let after = label(shot, focused: focused, frontmost: frontmostAfter, windows: windowsAfter)
                let settled = WindowPlacement.settled(
                    before: label(shot, focused: focused, frontmost: frontmost, windows: windows), after: after
                )
                // She switched windows during the capture: skip once, the next tick sees the settled window.
                // A title that changes every tick (timer, video time, running command) never settles, so the
                // second time record anyway, under the post-capture label: the pixels are composited during
                // captureAll, much closer to that read than to the one before the gate.
                if !settled && unsettled.insert(shot.index).inserted { continue }
                unsettled.remove(shot.index)
                let top = after
                let image = shot.image
                let thumbnail = await Task.detached(priority: .utility) { ImageCodec.thumbnail(of: image) }.value
                let signature = FrameSignature(thumbnail: thumbnail, bundleID: top?.bundleID, windowTitle: top?.title)
                let previous = memory[shot.index]
                let dayChanged = previous.map { $0.day != today } ?? false
                let decision = dayChanged
                    ? FrameDecision.record(saveImage: true)
                    : policy.decide(current: signature, previous: previous?.signature, lastImageAt: previous?.imageAt, now: now)
                switch decision {
                case .unchanged:
                    open[shot.index]?.end = now
                case .record(let saveImage):
                    let freshImage = { policy.needsFreshImage(decided: saveImage, newLineCount: $0) }
                    let pid = focused && top?.bundleID == frontmostAfter?.bundleIdentifier ? frontmostAfter?.processIdentifier : nil
                    try await record(shot, top: top, focused: focused, pid: pid, signature: signature, freshImage: freshImage, at: now)
                    kept += 1
                }
            }
            return .captured(kept: kept)
        } catch {
            await closeAll(at: now)
            return .failed(error)
        }
    }

    func record(_ event: EventRecord) {
        Task { await worker.append(event) }
    }

    /// Writes every open frame asynchronously and forgets each display's history, so the next frame after a gap is a full record.
    func closeAll(at date: Date) async {
        for display in Array(open.keys) { await close(display: display, at: date) }
        memory.removeAll()
        unsettled.removeAll()
    }

    /// Synchronous flush for app termination when background tasks will not outlive the process.
    func closeAllSync(at date: Date) {
        for display in Array(open.keys) {
            guard var frame = open.removeValue(forKey: display) else { continue }
            frame.end = max(frame.end, date)
            try? store.append(frame)
        }
        memory.removeAll()
        unsettled.removeAll()
    }

    private func record(
        _ shot: DisplayShot, top: WindowInfo?, focused: Bool, pid: pid_t?, signature: FrameSignature,
        freshImage: (_ newLineCount: Int) -> Bool, at now: Date
    ) async throws {
        await close(display: shot.index, at: now)
        let id = DayStamp(now, in: store.timeZone).frameID(display: shot.index)
        let previous = memory[shot.index]

        let lines = await TextRecognizer.lines(in: shot.image)
        // The text is filed under the top window, so it's that window's text; a terminal behind a small dialog isn't.
        let own = top.map { WindowPlacement.lines(lines, inside: $0.bounds, on: shot.bounds) } ?? lines
        let ocr = Secrets.redact(own.map(\.text).joined(separator: "\n"))
        let screenText = own.count == lines.count ? ocr : Secrets.redact(lines.map(\.text).joined(separator: "\n"))
        let secretOnScreen = screenText.contains(Secrets.placeholder)
        let title = ChatHeader.title(top?.title, lines: lines)
        let place = await Task.detached { pid.flatMap(WindowContext.place(of:)) }.value
        let day = store.day(of: now)
        // Same window, same day, and something already on record: continue the visit.
        let visit = previous.flatMap {
            !$0.seen.isEmpty && $0.day == day && $0.signature.bundleID == signature.bundleID && $0.title == title ? $0 : nil
        }
        let newLines = visit.map { TextDelta.newLines(ocr, seen: $0.seen) } ?? []
        let seen = visit.map { $0.seen.union(newLines) } ?? TextDelta.lineSet(ocr)

        // Image paths are relative to the day folder, so a new day always gets its own image.
        let shared = previous.flatMap { !freshImage(newLines.count) && store.day(of: $0.imageAt) == day ? $0 : nil }
        let image: String
        if let reused = shared?.image {
            image = reused
        } else {
            image = try await worker.writeImage(shot.image, id: id, at: now)
        }

        memory[shot.index] = DisplayMemory(signature: signature, title: title, seen: seen, day: day, image: image, imageAt: shared?.imageAt ?? now)
        open[shot.index] = FrameRecord(
            id: id, start: now, end: now, display: shot.index, focused: focused,
            app: top?.app, bundleID: top?.bundleID, windowTitle: title, place: place, image: image,
            text: visit == nil && !ocr.isEmpty ? ocr : nil, newLines: newLines.isEmpty ? nil : newLines,
            secretOnScreen: secretOnScreen ? true : nil
        )
    }

    /// The window a display's shot is filed under.
    private func label(_ shot: DisplayShot, focused: Bool, frontmost: NSRunningApplication?, windows: [WindowInfo]) -> WindowInfo? {
        WindowPlacement.topWindow(
            on: shot.bounds, among: windows,
            preferring: focused ? frontmost?.bundleIdentifier : nil, ownBundleID: ownBundleID
        ) ?? (focused ? windowless(frontmost, on: shot.bounds) : nil)
    }

    /// The frontmost app when it has no window here, e.g. Finder showing just the desktop.
    private func windowless(_ app: NSRunningApplication?, on bounds: CGRect) -> WindowInfo? {
        guard let name = app?.localizedName,
              !SystemApps.isIgnored(app: name, bundleID: app?.bundleIdentifier, ownBundleID: ownBundleID)
        else { return nil }
        return WindowInfo(app: name, bundleID: app?.bundleIdentifier, title: nil, bounds: bounds, layer: 0)
    }

    private func close(display: Int, at date: Date) async {
        guard var frame = open.removeValue(forKey: display) else { return }
        frame.end = max(frame.end, date)
        await worker.append(frame)
    }

    private func logTransition(to gate: CaptureGate, at date: Date, app: String?) {
        defer { lastGate = gate }
        guard gate != lastGate, lastGate != nil || gate != .capture else { return }
        switch gate {
        case .capture: record(EventRecord(at: date, kind: .active))
        case .skip(let reason): record(EventRecord(at: date, kind: reason.eventKind, app: reason == .excludedApp ? nil : app))
        }
    }
}
