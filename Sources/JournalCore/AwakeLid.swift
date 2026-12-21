import Foundation

public struct RunningProcess: Equatable, Sendable {
    public let pid: Int32
    public let parent: Int32
    public let startedAt: Int
    public let name: String
    /// Processor time used since it started.
    public let cpuSeconds: Double

    public init(pid: Int32, parent: Int32, startedAt: Int, name: String, cpuSeconds: Double = 0) {
        self.pid = pid
        self.parent = parent
        self.startedAt = startedAt
        self.name = name
        self.cpuSeconds = cpuSeconds
    }
}

public struct ProcessTree: Sendable {
    private let children: [Int32: [RunningProcess]]
    private let byPID: [Int32: RunningProcess]

    public init(_ processes: [RunningProcess]) {
        children = Dictionary(grouping: processes.filter { $0.parent != $0.pid }, by: \.parent)
        byPID = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The process and everything it started, parents before children.
    public func family(of pid: Int32) -> [RunningProcess] {
        guard let root = byPID[pid] else { return [] }
        var family = [root]
        var seen: Set<Int32> = [pid]
        var next = 0
        while next < family.count {
            for child in children[family[next].pid] ?? [] where seen.insert(child.pid).inserted {
                family.append(child)
            }
            next += 1
        }
        return family
    }

    public func hasAncestor(_ process: RunningProcess, where matches: (RunningProcess) -> Bool) -> Bool {
        var seen: Set<Int32> = [process.pid]
        var current = byPID[process.parent]
        while let ancestor = current, seen.insert(ancestor.pid).inserted {
            if matches(ancestor) { return true }
            current = byPID[ancestor.parent]
        }
        return false
    }
}

public enum AwakeFreezeMode: String, CaseIterable, Sendable {
    case off
    case listed
    case allExcept
}

/// Which apps pause while the lid is closed: the listed ones, or every app but the kept ones.
public struct AwakeFreezePolicy: Equatable, Sendable {
    public var mode: AwakeFreezeMode
    public var frozenApps: [String]
    public var keptApps: [String]

    public static let defaultFrozenApps = ["com.tinyspeck.slackmacgap", "net.whatsapp.WhatsApp", "com.hnc.Discord"]
    public static let defaultKeptApps = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm",
        "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "dev.zed.Zed",
        "com.anthropic.claudefordesktop", "com.openai.codex", "com.docker.docker",
    ]

    public init(
        mode: AwakeFreezeMode = .listed,
        frozenApps: [String] = AwakeFreezePolicy.defaultFrozenApps,
        keptApps: [String] = AwakeFreezePolicy.defaultKeptApps
    ) {
        self.mode = mode
        self.frozenApps = frozenApps
        self.keptApps = keptApps
    }

    func pauses(_ bundleID: String) -> Bool {
        switch mode {
        case .off: false
        case .listed: frozenApps.contains(bundleID)
        case .allExcept: !keptApps.contains(bundleID)
        }
    }
}

public struct GUIApp: Equatable, Sendable {
    public let bundleID: String
    public let pid: Int32

    public init(bundleID: String, pid: Int32) {
        self.bundleID = bundleID
        self.pid = pid
    }
}

public enum AppFreezer {
    /// Pausing these would hang the desktop itself.
    static let neverPaused: Set<String> = ["com.apple.finder", "com.apple.dock", "com.apple.loginwindow", "com.apple.systemuiserver"]

    /// Every process to pause for the lid-closed stretch. An app that has an agent, Screen Journal, or a hold on
    /// system sleep anywhere in its family keeps running whatever the policy says: the session exists for that work.
    public static func targets(
        apps: [GUIApp],
        processes: [RunningProcess],
        policy: AwakeFreezePolicy,
        ownPID: Int32,
        agentNames: [String],
        holdingSleep: Set<Int32> = []
    ) -> [FrozenProcess] {
        let tree = ProcessTree(processes)
        let agents = Set(agentNames.map { $0.lowercased() })
        var targets: [FrozenProcess] = []
        var taken: Set<Int32> = []
        for app in apps where policy.pauses(app.bundleID) && !neverPaused.contains(app.bundleID.lowercased()) {
            let family = tree.family(of: app.pid)
            let isWorking = family.contains {
                $0.pid == ownPID || agents.contains($0.name.lowercased()) || holdingSleep.contains($0.pid)
            }
            guard !isWorking else { continue }
            for process in family where taken.insert(process.pid).inserted {
                targets.append(FrozenProcess(pid: process.pid, startedAt: process.startedAt))
            }
        }
        return targets
    }
}

/// What happened while the lid was closed, told once when it opens.
public struct ClosedLidReport: Codable, Equatable, Sendable {
    public let closedAt: Date
    public let openedAt: Date
    public let batteryAtClose: Int?
    public let batteryAtOpen: Int?
    public let networkDrops: Int
    public let hotspotTime: TimeInterval
    public let finishedAgents: [String]
    /// Set when the session ended before the lid opened.
    public let endReason: AwakeEndReason?

    public init(
        closedAt: Date,
        openedAt: Date,
        batteryAtClose: Int?,
        batteryAtOpen: Int?,
        networkDrops: Int,
        hotspotTime: TimeInterval,
        finishedAgents: [String],
        endReason: AwakeEndReason? = nil
    ) {
        self.closedAt = closedAt
        self.openedAt = openedAt
        self.batteryAtClose = batteryAtClose
        self.batteryAtOpen = batteryAtOpen
        self.networkDrops = networkDrops
        self.hotspotTime = hotspotTime
        self.finishedAgents = finishedAgents
        self.endReason = endReason
    }

    /// Too short to be worth telling: the lid was only tapped shut.
    public var isWorthTelling: Bool {
        openedAt.timeIntervalSince(closedAt) >= 60 || endReason != nil
    }

    public func summary(in language: Language) -> String {
        var parts = [language("Closed %@", AwakeSession.formatDuration(openedAt.timeIntervalSince(closedAt)))]
        if let batteryAtClose, let batteryAtOpen, batteryAtOpen != batteryAtClose {
            let change = batteryAtOpen - batteryAtClose
            parts.append(language("battery %@%%", change > 0 ? "+\(change)" : "−\(-change)"))
        }
        if hotspotTime >= 60 {
            parts.append(language("hotspot %@", AwakeSession.formatDuration(hotspotTime)))
        }
        if networkDrops == 1 {
            parts.append(language("1 network drop"))
        } else if networkDrops > 1 {
            parts.append(language("%@ network drops", "\(networkDrops)"))
        }
        if !finishedAgents.isEmpty {
            parts.append(language("%@ finished", finishedAgents.joined(separator: ", ")))
        }
        if let endReason, let ending = Self.ending(endReason) {
            parts.append(language(ending))
        }
        return parts.joined(separator: " · ")
    }

    private static func ending(_ reason: AwakeEndReason) -> String? {
        switch reason {
        case .timer: "timer ended"
        case .batteryFloor: "stopped on low battery"
        case .thermalCritical, .closedLidHeat: "stopped on heat"
        case .user, .quit, .backstop, .startFailed: nil
        }
    }
}
