import AppKit
import CoreAudio
import Darwin
import Foundation
import JournalCore

/// Reads active Core Audio processes (mic input & audio output) and visible windows without requesting mic access.
enum AudioProcessMonitor {
    static func probe(
        scope: MeetingDetector.ProbeScope,
        ownPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        excludedBundleIDs: Set<String>,
        mutedBundleIDs: Set<String>,
        isLocked: Bool,
        isDictating: Bool,
        micLevel: Float = 0,
        systemLevel: Float = 0
    ) -> MeetingProbe {
        let activeApps = scope == .levels || isLocked ? [] : activeAudioApps()
        var windows: [VisibleWindowInfo] = []
        if scope == .candidates && !isDictating {
            let inputs = activeApps.filter {
                $0.isInputRunning && $0.pid != ownPID && !excludedBundleIDs.contains($0.bundleID) && !mutedBundleIDs.contains($0.bundleID)
            }
            if !inputs.isEmpty {
                let browsers = inputs.filter { MeetingDetector.browserBundles.contains($0.bundleID) }
                windows = visibleWindows(resolvingPlaceFor: Set(browsers.map(\.pid)))
            }
        }
        return MeetingProbe(
            now: Date(),
            activeAudioApps: activeApps,
            visibleWindows: windows,
            ownPID: ownPID,
            excludedBundleIDs: excludedBundleIDs,
            mutedBundleIDs: mutedBundleIDs,
            isLocked: isLocked,
            isDictating: isDictating,
            micLevel: micLevel,
            systemLevel: systemLevel
        )
    }

    /// Queries Core Audio's process object list (macOS 14+) and rolls up helper PIDs to their owning app.
    static func activeAudioApps() -> [AudioAppActivity] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var objects = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else {
            return []
        }

        let inputs = Set(objects.filter { readUInt32($0, selector: kAudioProcessPropertyIsRunningInput) != 0 })
        guard !inputs.isEmpty else { return [] }

        // Merge helper processes (e.g. Chrome Renderer / Audio Service) under their owning top-level bundleID.
        var mergedByBundle: [String: AudioAppActivity] = [:]
        for obj in objects {
            let inputRunning = inputs.contains(obj)
            let outputRunning = readUInt32(obj, selector: kAudioProcessPropertyIsRunningOutput) != 0
            guard inputRunning || outputRunning else { continue }

            let rawPID = pid_t(readInt32(obj, selector: kAudioProcessPropertyPID))
            let rawBundle = readString(obj, selector: kAudioProcessPropertyBundleID)
            let resolved = resolveOwningApp(pid: rawPID, rawBundleID: rawBundle)
            guard !resolved.bundleID.isEmpty else { continue }

            if let existing = mergedByBundle[resolved.bundleID] {
                mergedByBundle[resolved.bundleID] = AudioAppActivity(
                    pid: existing.pid,
                    bundleID: existing.bundleID,
                    name: existing.name,
                    isInputRunning: existing.isInputRunning || inputRunning,
                    isOutputRunning: existing.isOutputRunning || outputRunning
                )
            } else {
                mergedByBundle[resolved.bundleID] = AudioAppActivity(
                    pid: resolved.pid,
                    bundleID: resolved.bundleID,
                    name: resolved.name,
                    isInputRunning: inputRunning,
                    isOutputRunning: outputRunning
                )
            }
        }
        return Array(mergedByBundle.values)
    }

    private static func visibleWindows(resolvingPlaceFor browserPIDs: Set<Int32>) -> [VisibleWindowInfo] {
        let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var placeCache: [Int32: String?] = [:]
        var result: [VisibleWindowInfo] = []

        for w in raw {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID else { continue }
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            guard layer == 0 else { continue }
            let title = (w[kCGWindowName as String] as? String) ?? ""
            let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
            var place: String? = nil
            if browserPIDs.contains(pid) {
                if let cached = placeCache[pid] {
                    place = cached
                } else {
                    let fetched = WindowContext.place(of: pid)
                    placeCache[pid] = .some(fetched)
                    place = fetched
                }
            }
            if !title.isEmpty || place != nil {
                result.append(VisibleWindowInfo(ownerPID: pid, bundleID: bundleID, title: title, place: place))
            }
        }
        return result
    }

    /// Walks up `ppid` via `proc_pidinfo` when a helper process (Chromium/Electron) holds the mic.
    private static func resolveOwningApp(pid: pid_t, rawBundleID: String?) -> (pid: pid_t, bundleID: String, name: String) {
        if let rawBundleID, MeetingDetector.knownCallBundles.contains(rawBundleID) {
            let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? rawBundleID.components(separatedBy: ".").last ?? rawBundleID
            return (pid, rawBundleID, name)
        }

        var cursor = pid
        for _ in 0..<5 where cursor > 1 {
            if let app = NSRunningApplication(processIdentifier: cursor),
               let bundle = app.bundleIdentifier,
               !bundle.contains(".helper"),
               !bundle.hasSuffix(".renderer") {
                return (cursor, bundle, app.localizedName ?? bundle)
            }
            let parent = parentPID(of: cursor)
            if parent <= 1 || parent == cursor { break }
            cursor = parent
        }

        if let app = NSRunningApplication(processIdentifier: pid), let bundle = app.bundleIdentifier {
            return (pid, bundle, app.localizedName ?? bundle)
        }
        let fallbackBundle = rawBundleID ?? ""
        let fallbackName = fallbackBundle.components(separatedBy: ".").last ?? fallbackBundle
        return (pid, fallbackBundle, fallbackName)
    }

    private static func parentPID(of pid: pid_t) -> pid_t {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let res = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard res == size else { return 0 }
        return pid_t(info.pbi_ppid)
    }

    private static func readUInt32(_ object: AudioObjectID, selector: AudioObjectPropertySelector) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : 0
    }

    private static func readInt32(_ object: AudioObjectID, selector: AudioObjectPropertySelector) -> Int32 {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Int32 = 0
        var size = UInt32(MemoryLayout<Int32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : 0
    }

    private static func readString(_ object: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, let value else {
            return nil
        }
        return value.takeRetainedValue() as String
    }
}
