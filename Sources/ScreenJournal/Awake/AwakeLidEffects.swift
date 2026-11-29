import AppKit
import CoreAudio
import Darwin
import Foundation
import IOKit
import JournalCore

/// Tells when the power manager reports a change, which includes the lid opening or closing.
/// The listener re-reads the lid itself, so an unrelated message costs one cheap check.
final class LidWatcher {
    private var port: IONotificationPortRef?
    private var notification: io_object_t = 0
    private let onChange: @MainActor () -> Void

    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
    }

    func start() {
        guard port == nil else { return }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        defer { IOObjectRelease(service) }
        IONotificationPortSetDispatchQueue(port, .main)
        let status = IOServiceAddInterestNotification(
            port, service, kIOGeneralInterest,
            { context, _, _, _ in
                guard let context else { return }
                let watcher = Unmanaged<LidWatcher>.fromOpaque(context).takeUnretainedValue()
                MainActor.assumeIsolated { watcher.onChange() }
            },
            Unmanaged.passUnretained(self).toOpaque(), &notification
        )
        guard status == KERN_SUCCESS else {
            IONotificationPortDestroy(port)
            return
        }
        self.port = port
    }

    func stop() {
        if notification != 0 {
            IOObjectRelease(notification)
            notification = 0
        }
        if let port {
            IONotificationPortDestroy(port)
            self.port = nil
        }
    }

    deinit { stop() }
}

enum ProcessTable {
    private static let secondsPerTick: Double = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }()

    static func read() -> [RunningProcess] {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        return pids.prefix(max(0, count)).compactMap(process)
    }

    /// When the process started, in seconds since 1970; nil once it has exited.
    static func startTime(of pid: pid_t) -> Int? {
        bsdInfo(of: pid).map { Int($0.pbi_start_tvsec) }
    }

    private static func process(_ pid: pid_t) -> RunningProcess? {
        guard pid > 0, var info = bsdInfo(of: pid) else { return nil }
        let executable = withUnsafeBytes(of: &info.pbi_name) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        return RunningProcess(
            pid: pid,
            parent: pid_t(info.pbi_ppid),
            startedAt: Int(info.pbi_start_tvsec),
            name: commandName(of: pid) ?? executable,
            cpuSeconds: cpuSeconds(of: pid)
        )
    }

    /// The name it was launched by, as `ps` shows it. Claude Code's executable file is named after its version,
    /// so only the launch name says `claude`.
    private static func commandName(of pid: pid_t) -> String? {
        var query = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&query, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&query, 3, &bytes, &size, nil, 0) == 0 else { return nil }
        let afterCount = bytes.prefix(size).dropFirst(MemoryLayout<Int32>.size)
        let afterExecutablePath = afterCount.drop { $0 != 0 }.drop { $0 == 0 }
        let launchedAs = String(decoding: afterExecutablePath.prefix { $0 != 0 }, as: UTF8.self)
        let name = URL(filePath: launchedAs).lastPathComponent
        return launchedAs.isEmpty || name.isEmpty ? nil : name
    }

    private static func bsdInfo(of pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }

    /// Zero for processes owned by someone else, which the kernel won't describe.
    private static func cpuSeconds(of pid: pid_t) -> Double {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return 0 }
        return Double(info.pti_total_user + info.pti_total_system) * secondsPerTick
    }
}

/// Pauses and resumes processes. A pid whose start time no longer matches belongs to another process and is left alone.
enum ProcessFreezer {
    static func pause(_ processes: [FrozenProcess]) {
        signal(processes, SIGSTOP)
    }

    static func resume(_ processes: [FrozenProcess]) {
        signal(processes.reversed(), SIGCONT)
    }

    private static func signal(_ processes: [FrozenProcess], _ signal: Int32) {
        for process in processes where ProcessTable.startTime(of: process.pid) == process.startedAt {
            kill(process.pid, signal)
        }
    }
}

enum RunningApps {
    @MainActor
    static func withWindows() -> [GUIApp] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular, let bundleID = app.bundleIdentifier else { return nil }
            return GUIApp(bundleID: bundleID, pid: app.processIdentifier)
        }
    }
}

/// The mute switch of the sound output in use.
enum OutputMute {
    static func isMuted() -> Bool? {
        guard let device = defaultOutput() else { return nil }
        var address = muteAddress
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &muted) == noErr else { return nil }
        return muted != 0
    }

    @discardableResult
    static func set(_ muted: Bool) -> Bool {
        guard let device = defaultOutput() else { return false }
        var address = muteAddress
        var value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    private static var muteAddress: AudioObjectPropertyAddress {
        AudioInputs.address(kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput)
    }

    private static func defaultOutput() -> AudioDeviceID? {
        var address = AudioInputs.address(kAudioHardwarePropertyDefaultOutputDevice)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown
        else { return nil }
        return device
    }
}

/// Locks the screen at once through the login framework, the call the Lock Screen menu item makes.
enum ScreenLock {
    static func lockNow() {
        guard let login = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_NOW),
              let symbol = dlsym(login, "SACLockScreenImmediate")
        else { return }
        typealias Lock = @convention(c) () -> Int32
        _ = unsafeBitCast(symbol, to: Lock.self)()
    }
}

/// Puts back what the journal says Screen Journal changed. A power setting that can't be put back stays journaled
/// for the next try.
enum AwakeUndo {
    static func lidChanges(in journal: AwakeJournal) -> AwakeJournal {
        var journal = journal
        ProcessFreezer.resume(journal.frozen)
        journal.frozen = []
        if journal.mutedByUs {
            OutputMute.set(false)
            journal.mutedByUs = false
        }
        return journal
    }

    static func everything(in journal: AwakeJournal) -> (journal: AwakeJournal, errors: [String]) {
        var journal = lidChanges(in: journal)
        var errors: [String] = []
        if journal.sleepDisabledByUs {
            do {
                try PmsetBridge.setSleepDisabled(false)
                journal.sleepDisabledByUs = false
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        if journal.lowPowerSetByUs {
            do {
                try PmsetBridge.setLowPowerMode(false)
                journal.lowPowerSetByUs = false
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        return (journal, errors)
    }
}
