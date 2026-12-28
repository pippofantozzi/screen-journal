import Foundation

/// Tells working agents from idle ones by the processor time their process families use between two looks,
/// or by a hold on system sleep anywhere in the family, which is how agent apps announce work.
/// Measured on an M-series Mac: a working Claude Code session uses 6–7% of a core, an idle one about 1%.
public struct AgentActivity: Equatable, Sendable {
    public static let defaultNames = ["claude", "codex", "agy", "cursor-agent"]
    /// Whatever else runs inside these counts as work too: builds, scripts, servers.
    public static let defaultTerminals = ["ghostty", "tmux"]
    /// Hold system sleep exactly while their agents run, so only the hold counts; their own drawing never does.
    /// Matched by prefix: "T3 Code" covers "T3 Code (Beta)".
    public static let holdingApps = ["T3 Code"]
    public static let busyShare = 0.03
    /// An agent that stopped working this long ago has finished, not paused between steps.
    public static let settledAfter: TimeInterval = 60

    private var cpuAtLastLook: [FrozenProcess: Double] = [:]
    private var lastLook: Date?
    private var lastBusy: [FrozenProcess: (name: String, at: Date)] = [:]
    public private(set) var busy: [String] = []
    /// The holding apps among `busy`.
    public private(set) var holding: [String] = []

    public init() {}

    public static func == (a: AgentActivity, b: AgentActivity) -> Bool {
        a.cpuAtLastLook == b.cpuAtLastLook && a.lastLook == b.lastLook && a.busy == b.busy && a.holding == b.holding
    }

    /// A holding app says exactly when it works, so it always keeps the Mac awake. The rest is a guess from
    /// processor time, and counts only when asked for.
    public func keepsAwake(countingAllAgents: Bool) -> Bool {
        !(countingAllAgents ? busy : holding).isEmpty
    }

    /// The names of the agents working now, one per session, then of the terminals with other work running in them,
    /// then of the holding apps. A terminal's own drawing and the agents inside it are left out of its count.
    /// `holdingSleep` are the processes holding system sleep off, or that one is held for.
    @discardableResult
    public mutating func observe(
        processes: [RunningProcess],
        names: [String],
        terminals: [String] = [],
        apps: [String] = [],
        holdingSleep: Set<Int32> = [],
        now: Date
    ) -> [String] {
        let wanted = Set(names.map { $0.lowercased() })
        let hosts = Set(terminals.map { $0.lowercased() }).subtracting(wanted)
        let appPrefixes = apps.map { $0.lowercased() }
        let isAgent = { (process: RunningProcess) in wanted.contains(process.name.lowercased()) }
        let isTerminal = { (process: RunningProcess) in hosts.contains(process.name.lowercased()) }
        let isApp = { (process: RunningProcess) in
            let name = process.name.lowercased()
            return appPrefixes.contains { name.hasPrefix($0) }
        }
        let tree = ProcessTree(processes)
        let agents = processes.filter { isAgent($0) && !tree.hasAncestor($0, where: isAgent) }
        let agentFamilies = agents.map { tree.family(of: $0.pid) }
        let inAnAgent = Set(agentFamilies.joined().map(\.pid))
        let terminalFamilies = processes
            .filter { isTerminal($0) && !tree.hasAncestor($0, where: isTerminal) }
            .map { terminal in (terminal, tree.family(of: terminal.pid).dropFirst().filter { !inAnAgent.contains($0.pid) }) }
        let appFamilies = processes
            .filter { isApp($0) && !tree.hasAncestor($0, where: isApp) }
            .map { ($0, tree.family(of: $0.pid)) }
        let watched = zip(agents, agentFamilies).map { ($0, Array($1), true) }
            + terminalFamilies.map { ($0.0, Array($0.1), true) }
            + appFamilies.map { ($0.0, $0.1, false) }
        let elapsed = lastLook.map { now.timeIntervalSince($0) } ?? 0

        var cpuNow: [FrozenProcess: Double] = [:]
        busy = []
        holding = []
        for (root, family, countsProcessor) in watched {
            let key = FrozenProcess(pid: root.pid, startedAt: root.startedAt)
            let used = family.reduce(0) { $0 + $1.cpuSeconds }
            cpuNow[key] = used
            let holdsSleep = family.contains { holdingSleep.contains($0.pid) }
            let usesProcessor = countsProcessor && elapsed > 0
                && cpuAtLastLook[key].map { (used - $0) / elapsed >= Self.busyShare } == true
            guard holdsSleep || usesProcessor else { continue }
            busy.append(root.name)
            if !countsProcessor { holding.append(root.name) }
            lastBusy[key] = (root.name, now)
        }
        cpuAtLastLook = cpuNow
        lastLook = now
        lastBusy = lastBusy.filter { now.timeIntervalSince($0.value.at) < AwakeSession.maxDuration }
        return busy
    }

    /// Agents that worked at some point since `start` and have now stopped.
    public func finished(since start: Date, now: Date) -> [String] {
        let names = lastBusy.values
            .filter { $0.at >= start && now.timeIntervalSince($0.at) >= Self.settledAfter }
            .map(\.name)
        return Array(Set(names)).sorted()
    }
}
