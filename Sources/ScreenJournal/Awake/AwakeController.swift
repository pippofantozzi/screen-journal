import AppKit
import Foundation
import JournalCore
import Observation

/// Owns timed Keep Awake sessions: IOKit assertions, optional closed-lid `pmset disablesleep`,
/// crash-safe recovery journal + launchd backstop, battery/thermal safety floors, and CLI IPC.
@MainActor
@Observable
final class AwakeController {
    private(set) var session: AwakeSession?
    private(set) var journal: AwakeJournal = AwakeJournal()
    private(set) var countdownText: String = ""
    private(set) var closedLidProtected: Bool = false
    private(set) var sudoersReady: Bool = false
    private(set) var lastError: String?
    private(set) var busyAgents: [String] = []
    private(set) var lastReport: ClosedLidReport?

    var isActive: Bool { session != nil }

    /// Whose work moves the session's end ahead now; empty while only the timer counts.
    var keptAwakeBy: [String] {
        guard let session else { return [] }
        return session.followsAgents ? activity.busy : activity.holding
    }

    private let assertions = IOPMAssertionGuard()
    private var monitorTask: Task<Void, Never>?
    private var thermalObserver: NSObjectProtocol?
    private var ipcObserver: NSObjectProtocol?
    private var wasHot = false
    private var tickCount = 0

    private struct ClosedLid {
        let at: Date
        let battery: Int?
        let networkDrops: Int
        let hotspotTime: TimeInterval
        var sessionEnded: AwakeEndReason?
    }

    private var closedLid: ClosedLid?
    private var isReconcilingLid = false
    private var lidSettling: Task<Void, Never>?
    private var lidWatcher: LidWatcher?
    private var activity = AgentActivity()
    private var agentWatch: Task<Void, Never>?
    /// Stopped by her or by a safety floor: not restarted until the work going on now ends.
    private var autoStartHeldBack = false
    private var handoff = NetworkHandoff()
    private var isCheckingNetwork = false

    private var ownBundleID: String { Bundle.main.bundleIdentifier ?? AwakeIPC.defaultBundleID }

    func start() {
        startIPCListener()
        lidWatcher = LidWatcher { [weak self] in self?.lidMayHaveMoved() }
        lidWatcher?.start()
        startWatchingAgents()
        NetworkPath.shared.listen { [weak self] in
            Task { @MainActor in await self?.checkNetwork() }
        }
        Task {
            let ready = await Task.detached(priority: .utility) { PmsetBridge.isPasswordlessSudoAvailable() }.value
            self.sudoersReady = ready
            await self.reconcileOnLaunch()
        }
    }

    func recheckSudoers() {
        Task {
            let ready = await Task.detached(priority: .utility) { PmsetBridge.isPasswordlessSudoAvailable() }.value
            self.sudoersReady = ready
            self.writeStatus()
        }
    }

    /// Synchronous cleanup on app quit so Screen Journal never exits leaving sleep disabled.
    func stopSync() {
        stopMonitoring()
        if let ipcObserver {
            DistributedNotificationCenter.default().removeObserver(ipcObserver)
            self.ipcObserver = nil
        }
        lidWatcher?.stop()
        agentWatch?.cancel()
        assertions.releaseAll()
        _ = try? AwakeStore.withLock(timeout: 2.0) {
            try? AwakeStore.writeJournal(AwakeUndo.everything(in: AwakeStore.readJournal()).journal)
            AwakeStore.removeSession()
        }
        AwakeBackstopAgent.disarm()
        session = nil
        journal = AwakeJournal()
        countdownText = ""
        closedLidProtected = false
        writeStatus()
    }

    @discardableResult
    func startSession(duration: TimeInterval) async -> (ok: Bool, message: String) {
        let keepDisplayAwake = Preferences.currentAwakeConfig.keepDisplayAwake
        return await begin(AwakeSession.start(duration: duration, now: Date(), keepDisplayAwake: keepDisplayAwake))
    }

    /// Stays awake until the agents have been idle for a while, however long that takes.
    @discardableResult
    func startFollowingAgents() async -> (ok: Bool, message: String) {
        let keepDisplayAwake = Preferences.currentAwakeConfig.keepDisplayAwake
        return await begin(AwakeSession.followingAgents(now: Date(), keepDisplayAwake: keepDisplayAwake))
    }

    private func begin(_ next: AwakeSession) async -> (ok: Bool, message: String) {
        let config = Preferences.currentAwakeConfig
        let remaining = next.remaining(at: Date())

        let ready = await Task.detached(priority: .utility) { PmsetBridge.isPasswordlessSudoAvailable() }.value
        sudoersReady = ready

        var closedLid = false
        var errorMessage: String?

        // Always acquire process-scoped IOKit assertions first (works lid-open even without sudoers).
        assertions.acquire(keepDisplayAwake: config.keepDisplayAwake, timeout: remaining)

        let diskOutcome: (journal: AwakeJournal, closedLid: Bool, error: String?) = await Task.detached(priority: .userInitiated) {
            do {
                return try AwakeStore.withLock {
                    try AwakeStore.writeSession(next)
                    var diskJournal = AwakeStore.readJournal()
                    if ready {
                        AwakeBackstopAgent.arm()
                        diskJournal.sleepDisabledByUs = true
                        try AwakeStore.writeJournal(diskJournal)
                        do {
                            try PmsetBridge.setSleepDisabled(true)
                            return (diskJournal, true, nil)
                        } catch {
                            diskJournal.sleepDisabledByUs = false
                            try? AwakeStore.writeJournal(diskJournal)
                            AwakeBackstopAgent.disarm()
                            return (diskJournal, false, error.localizedDescription)
                        }
                    } else {
                        return (diskJournal, false, nil)
                    }
                }
            } catch {
                return (AwakeStore.readJournal(), false, error.localizedDescription)
            }
        }.value

        journal = diskOutcome.journal
        closedLid = diskOutcome.closedLid
        errorMessage = diskOutcome.error

        session = next
        closedLidProtected = closedLid
        lastError = errorMessage
        wasHot = false
        tickCount = 0
        handoff = NetworkHandoff()
        autoStartHeldBack = false
        countdownText = next.formattedRemaining(at: Date())
        if !config.hotspotName.isEmpty {
            // Read while she is here to allow it: a Keychain prompt behind a closed lid would never be answered.
            Task.detached(priority: .utility) { _ = HotspotPassword.secret.read() }
        }
        startMonitoring()
        await evaluateFloors()
        writeStatus()

        let mode = closedLid ? "lid-closed protected" : "lid-open only"
        if next.followsAgents {
            return (true, "Keeping Mac awake while agents work (\(mode)).")
        }
        return (true, "Keeping Mac awake for \(next.formattedRemaining(at: Date())) (\(mode)).")
    }

    @discardableResult
    func extendSession(by seconds: TimeInterval) async -> (ok: Bool, message: String) {
        guard let current = session else {
            return await startSession(duration: seconds)
        }
        let updated = current.extended(by: seconds, now: Date())
        let remaining = updated.remaining(at: Date())

        let saved: String? = await Task.detached(priority: .userInitiated) {
            do {
                try AwakeStore.withLock {
                    try AwakeStore.writeSession(updated)
                }
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value

        if let saved {
            lastError = saved
            writeStatus()
            return (false, saved)
        }

        session = updated
        assertions.renew(timeout: remaining)
        countdownText = updated.formattedRemaining(at: Date())
        lastError = nil
        writeStatus()
        return (true, "Extended Keep Awake — \(countdownText) remaining.")
    }

    @discardableResult
    func endSession(reason: AwakeEndReason = .user) async -> (ok: Bool, message: String) {
        stopMonitoring()
        assertions.releaseAll()

        let outcome: (journal: AwakeJournal, error: String?) = await Task.detached(priority: .userInitiated) {
            do {
                return try AwakeStore.withLock {
                    let undone = AwakeUndo.everything(in: AwakeStore.readJournal())
                    try? AwakeStore.writeJournal(undone.journal)
                    if !undone.journal.isDirty {
                        AwakeStore.removeSession()
                        AwakeBackstopAgent.disarm()
                    }
                    return (undone.journal, undone.errors.isEmpty ? nil : undone.errors.joined(separator: " "))
                }
            } catch {
                return (AwakeStore.readJournal(), error.localizedDescription)
            }
        }.value

        journal = outcome.journal
        session = nil
        countdownText = ""
        closedLidProtected = false
        wasHot = false
        lastError = outcome.error
        closedLid?.sessionEnded = reason
        autoStartHeldBack = reason.holdsBackAutoStart
        writeStatus()

        if reason.sleepsClosedLid, !outcome.journal.sleepDisabledByUs {
            let shouldSleep = await Task.detached(priority: .utility) {
                HardwareMonitor.isLidClosedWithoutExternalDisplay()
            }.value
            if shouldSleep {
                await Task.detached(priority: .utility) { ClosedLidSleeper.requestSleep() }.value
            }
        }

        if let error = outcome.error {
            return (false, "Stopped session with warning: \(error)")
        }
        return (true, "Keep Awake stopped; sleep restored.")
    }

    /// Live-applies Settings → Keep Awake toggle changes to a running session.
    func applySettingsChange() {
        guard let current = session else { return }
        let config = Preferences.currentAwakeConfig
        let updated = current.withDisplayAwake(config.keepDisplayAwake)
        session = updated
        assertions.setDisplayAwake(config.keepDisplayAwake, timeout: updated.remaining(at: Date()))
        Task {
            await Task.detached(priority: .utility) {
                try? AwakeStore.withLock { try? AwakeStore.writeSession(updated) }
            }.value
            await evaluateFloors()
            writeStatus()
        }
    }

    // MARK: - Launch Reconcile

    private func reconcileOnLaunch() async {
        let state: (session: AwakeSession?, journal: AwakeJournal) = await Task.detached(priority: .utility) {
            (try? AwakeStore.withLock { (AwakeStore.readSession(), AwakeStore.readJournal()) }) ?? (nil, AwakeJournal())
        }.value

        journal = state.journal
        if let saved = state.session, !saved.isExpired(at: Date()) {
            // Resume an unexpired session that survived a crash/relaunch.
            session = saved
            let remaining = saved.remaining(at: Date())
            assertions.acquire(keepDisplayAwake: saved.keepDisplayAwake, timeout: remaining)
            if sudoersReady {
                let reapplied = await Task.detached(priority: .utility) { () -> Bool in
                    AwakeBackstopAgent.arm()
                    do {
                        try PmsetBridge.setSleepDisabled(true)
                        return true
                    } catch {
                        return false
                    }
                }.value
                closedLidProtected = reapplied
            }
            countdownText = saved.formattedRemaining(at: Date())
            startMonitoring()
            await evaluateFloors()
            writeStatus()
        } else if state.session != nil || state.journal.isDirty {
            _ = await endSession(reason: .backstop)
        } else {
            AwakeBackstopAgent.disarm()
            writeStatus()
        }
    }

    // MARK: - Monitoring & Safety Floors

    private func startMonitoring() {
        stopMonitoring()
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.evaluateFloors()
            }
        }
        monitorTask = Task { [weak self] in
            while !Task.isCancelled, let self {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled else { break }
                await self.monitorTick()
            }
        }
    }

    private func stopMonitoring() {
        monitorTask?.cancel()
        monitorTask = nil
        if let thermalObserver {
            NotificationCenter.default.removeObserver(thermalObserver)
            self.thermalObserver = nil
        }
    }

    private func monitorTick() async {
        guard let saved = session else {
            stopMonitoring()
            return
        }
        await lookAtAgents()
        let current = await heldByBusyAgents(saved)
        let now = Date()
        if current.isExpired(at: now) {
            _ = await endSession(reason: .timer)
            return
        }
        await reconcileLid()
        await checkNetwork()
        guard isActive else { return }
        let formatted = current.formattedRemaining(at: now)
        if formatted != countdownText {
            countdownText = formatted
        }
        tickCount += 1
        await evaluateFloors()
        if tickCount % 2 == 0, closedLidProtected {
            await verifySleepStillHeld()
        }
        writeStatus()
    }

    private func evaluateFloors() async {
        guard isActive else { return }
        let config = Preferences.currentAwakeConfig
        let snapshot = await Task.detached(priority: .utility) { HardwareMonitor.readSnapshot() }.value

        switch snapshot.thermal {
        case .serious, .critical: wasHot = true
        case .nominal: wasHot = false
        case .fair: break
        }

        let actions = AwakeFloorRules.evaluate(
            batteryPercent: snapshot.batteryPercent,
            isCharging: snapshot.isCharging,
            thermal: snapshot.thermal,
            wasHot: wasHot,
            lidClosed: snapshot.lidClosed,
            lowPowerSetByUs: journal.lowPowerSetByUs,
            config: config
        )

        for action in actions {
            guard isActive else { return }
            switch action {
            case .endSession(let reason):
                _ = await endSession(reason: reason)
                return
            case .enableLowPower:
                await setLowPower(true)
            case .disableLowPower:
                await setLowPower(false)
            }
        }
    }

    private func setLowPower(_ on: Bool) async {
        guard sudoersReady else { return }
        let nextJournal: AwakeJournal? = await Task.detached(priority: .utility) {
            try? AwakeStore.withLock {
                var diskJournal = AwakeStore.readJournal()
                if on {
                    // Never take ownership of Low Power Mode if the user already enabled it manually.
                    guard let currentlyOn = try? PmsetBridge.isLowPowerModeOn(), currentlyOn == false else {
                        return diskJournal
                    }
                    diskJournal.lowPowerSetByUs = true
                    try AwakeStore.writeJournal(diskJournal)
                    do {
                        try PmsetBridge.setLowPowerMode(true)
                    } catch {
                        diskJournal.lowPowerSetByUs = false
                        try? AwakeStore.writeJournal(diskJournal)
                    }
                } else if diskJournal.lowPowerSetByUs {
                    do {
                        try PmsetBridge.setLowPowerMode(false)
                        diskJournal.lowPowerSetByUs = false
                        try AwakeStore.writeJournal(diskJournal)
                    } catch {
                        // Keep journaled so end/backstop retries.
                    }
                }
                return diskJournal
            }
        }.value
        if let nextJournal { journal = nextJournal }
    }

    private func verifySleepStillHeld() async {
        let stillHeld = await Task.detached(priority: .utility) { () -> Bool in
            guard let disabled = try? PmsetBridge.isSleepDisabled() else { return true }
            if disabled { return true }
            // Another daemon cleared SleepDisabled; re-apply while our session is active.
            return (try? AwakeStore.withLock {
                guard let s = AwakeStore.readSession(), !s.isExpired(at: Date()),
                      AwakeStore.readJournal().sleepDisabledByUs
                else { return true }
                try PmsetBridge.setSleepDisabled(true)
                return true
            }) ?? false
        }.value
        if !stillHeld {
            lastError = "SleepDisabled was reset by another process."
        }
    }

    // MARK: - Agents

    private func lookAtAgents() async {
        let config = Preferences.currentAwakeConfig
        let (processes, holds) = await Task.detached(priority: .utility) { (ProcessTable.read(), SleepHolds.read()) }.value
        busyAgents = activity.observe(
            processes: processes, names: config.agentNames, terminals: config.terminalNames,
            apps: AgentActivity.holdingApps, holdingSleep: holds, now: Date()
        )
    }

    private func heldByBusyAgents(_ current: AwakeSession) async -> AwakeSession {
        guard activity.keepsAwake(countingAllAgents: current.followsAgents) else { return current }
        let held = current.heldByAgents(at: Date())
        guard held != current else { return current }
        await Task.detached(priority: .utility) {
            try? AwakeStore.withLock { try? AwakeStore.writeSession(held) }
        }.value
        session = held
        assertions.renew(timeout: held.remaining(at: Date()))
        return held
    }

    private var workStartsSession: Bool {
        activity.keepsAwake(countingAllAgents: Preferences.currentAwakeConfig.startsWithAgents)
    }

    /// While no session runs: starts one when T3 Code begins working, or any agent if she asked for that,
    /// and notices a lid that opened after the session ended behind it.
    private func startWatchingAgents() {
        agentWatch = Task { [weak self] in
            while !Task.isCancelled, let self {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled, !self.isActive else { continue }
                await self.reconcileLid()
                await self.lookAtAgents()
                if !self.workStartsSession {
                    self.autoStartHeldBack = false
                } else if !self.autoStartHeldBack, !self.isActive {
                    if Preferences.currentAwakeConfig.startsWithAgents {
                        _ = await self.startFollowingAgents()
                    } else {
                        _ = await self.startSession(duration: AwakeSession.agentIdleGrace)
                    }
                }
            }
        }
    }

    // MARK: - Lid

    private func lidMayHaveMoved() {
        lidSettling?.cancel()
        lidSettling = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.reconcileLid()
        }
    }

    private func reconcileLid() async {
        guard !isReconcilingLid, isActive || closedLid != nil || journal.hasLidChanges else { return }
        isReconcilingLid = true
        defer { isReconcilingLid = false }
        let isClosed = await Task.detached(priority: .utility) { HardwareMonitor.isLidClosedWithoutExternalDisplay() }.value
        if isClosed, closedLid == nil, isActive, closedLidProtected {
            await lidDidClose()
        } else if !isClosed, closedLid != nil || journal.hasLidChanges {
            await lidDidOpen()
        }
    }

    private func lidDidClose() async {
        let config = Preferences.currentAwakeConfig
        let now = Date()
        let apps = RunningApps.withWindows()
        let ownPID = ProcessInfo.processInfo.processIdentifier
        lastReport = nil

        let outcome: (battery: Int?, journal: AwakeJournal?) = await Task.detached(priority: .userInitiated) {
            let battery = HardwareMonitor.readBattery().percent
            let journal = try? AwakeStore.withLock { () -> AwakeJournal in
                var diskJournal = AwakeStore.readJournal()
                let targets = AppFreezer.targets(
                    apps: apps, processes: ProcessTable.read(), policy: config.freeze, ownPID: ownPID,
                    agentNames: config.agentNames, holdingSleep: SleepHolds.read()
                )
                let mutes = config.muteOnLidClose && OutputMute.isMuted() == false
                diskJournal.frozen = Array(Set(diskJournal.frozen).union(targets))
                diskJournal.mutedByUs = diskJournal.mutedByUs || mutes
                try AwakeStore.writeJournal(diskJournal)
                if mutes { OutputMute.set(true) }
                ProcessFreezer.pause(targets)
                return diskJournal
            }
            if config.lockOnLidClose { ScreenLock.lockNow() }
            return (battery, journal)
        }.value

        if let journal = outcome.journal { self.journal = journal }
        closedLid = ClosedLid(
            at: now, battery: outcome.battery,
            networkDrops: handoff.drops, hotspotTime: handoff.hotspotTime(at: now), sessionEnded: nil
        )
        await evaluateFloors()
    }

    private func lidDidOpen() async {
        let restored: (battery: Int?, journal: AwakeJournal?) = await Task.detached(priority: .userInitiated) {
            let journal = try? AwakeStore.withLock { () -> AwakeJournal in
                let undone = AwakeUndo.lidChanges(in: AwakeStore.readJournal())
                try AwakeStore.writeJournal(undone)
                return undone
            }
            return (HardwareMonitor.readBattery().percent, journal)
        }.value
        if let journal = restored.journal { self.journal = journal }

        guard let closed = closedLid else { return }
        closedLid = nil
        let now = Date()
        let report = ClosedLidReport(
            closedAt: closed.at,
            openedAt: now,
            batteryAtClose: closed.battery,
            batteryAtOpen: restored.battery,
            networkDrops: handoff.drops - closed.networkDrops,
            hotspotTime: handoff.hotspotTime(at: now) - closed.hotspotTime,
            finishedAgents: activity.finished(since: closed.at, now: now),
            endReason: closed.sessionEnded
        )
        guard report.isWorthTelling else { return }
        lastReport = report
        Notifier.post(title: "Screen Journal", body: report.summary(in: Preferences.currentLanguage))
        writeStatus()
    }

    // MARK: - Network

    private func checkNetwork() async {
        guard isActive, !isCheckingNetwork else { return }
        isCheckingNetwork = true
        defer { isCheckingNetwork = false }
        let config = Preferences.currentAwakeConfig
        let home = handoff.homeToLookFor(at: Date())
        let seen = await Task.detached(priority: .utility) {
            NetworkObservation(
                online: NetworkPath.shared.isOnline,
                wifiOn: WiFi.isOn(),
                network: WiFi.currentNetwork(),
                lookedForHome: home != nil,
                homeSignal: home.flatMap(WiFi.signal(of:))
            )
        }.value
        let actions = handoff.observe(seen, hotspot: config.hotspotName, now: Date())
        await Task.detached(priority: .utility) {
            for action in actions {
                switch action {
                case .joinHotspot:
                    guard let password = HotspotPassword.secret.read() else { continue }
                    _ = WiFi.join(config.hotspotName, password: password)
                case .returnHome(let name):
                    WiFi.rejoinKnown(name)
                case .nudgeAgents:
                    if config.nudgesTmux { Tmux.nudgeMarkedPanes() }
                }
            }
        }.value
    }

    // MARK: - CLI IPC & Status

    private func startIPCListener() {
        let bundleID = ownBundleID
        ipcObserver = DistributedNotificationCenter.default().addObserver(
            forName: AwakeIPC.commandNotification(for: bundleID),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let action = notification.userInfo?[AwakeIPC.actionKey] as? String
            let seconds = notification.userInfo?[AwakeIPC.secondsKey] as? Double
            let requestID = notification.userInfo?[AwakeIPC.requestIDKey] as? String
            Task { @MainActor in
                guard let self, let action else { return }
                let result: (ok: Bool, message: String)
                switch action {
                case "start":
                    result = await self.startSession(duration: seconds ?? AwakeSession.defaultDuration)
                case "follow":
                    result = await self.startFollowingAgents()
                case "extend":
                    result = await self.extendSession(by: seconds ?? 1800)
                case "stop":
                    result = await self.endSession(reason: .user)
                default:
                    result = (false, "Unknown awake IPC action: \(action)")
                }
                if let requestID {
                    DistributedNotificationCenter.default().postNotificationName(
                        AwakeIPC.replyNotification(for: bundleID),
                        object: nil,
                        userInfo: [
                            AwakeIPC.requestIDKey: requestID,
                            AwakeIPC.okKey: result.ok,
                            AwakeIPC.messageKey: result.message,
                        ],
                        deliverImmediately: true
                    )
                }
            }
        }
    }

    private func writeStatus() {
        let snapshot = AwakeStatusSnapshot(
            pid: ProcessInfo.processInfo.processIdentifier,
            active: isActive,
            session: session,
            closedLidProtected: closedLidProtected,
            sudoersReady: sudoersReady,
            lowPowerByUs: journal.lowPowerSetByUs,
            lastError: lastError,
            busyAgents: busyAgents,
            lastReport: lastReport,
            updatedAt: Date()
        )
        AwakeStore.writeStatus(snapshot)
    }
}
