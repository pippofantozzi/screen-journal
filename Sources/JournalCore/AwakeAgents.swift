import Foundation

/// Tells working agents from idle ones by the processor time their process families use between two looks.
/// Measured on an M-series Mac: a working Claude Code session uses 6–7% of a core, an idle one about 1%.
public struct AgentActivity: Equatable, Sendable {
    public static let defaultNames = ["claude", "codex", "agy", "cursor-agent"]
    /// Whatever else runs inside these counts as work too: builds, scripts, servers.
    public static let defaultTerminals = ["ghostty", "tmux"]
    public static let busyShare = 0.03
    /// An agent that stopped working this long ago has finished, not paused between steps.
    public static let settledAfter: TimeInterval = 60

    private var cpuAtLastLook: [FrozenProcess: Double] = [:]
    private var lastLook: Date?
    private var lastBusy: [FrozenProcess: (name: String, at: Date)] = [:]
    public private(set) var busy: [String] = []

    public init() {}

    public static func == (a: AgentActivity, b: AgentActivity) -> Bool {
        a.cpuAtLastLook == b.cpuAtLastLook && a.lastLook == b.lastLook && a.busy == b.busy
    }

    /// The names of the agents working now, one per session, then of the terminals with other work running in them.
    /// A terminal's own drawing and the agents inside it are left out of its count.
    @discardableResult
    public mutating func observe(processes: [RunningProcess], names: [String], terminals: [String] = [], now: Date) -> [String] {
        let wanted = Set(names.map { $0.lowercased() })
        let hosts = Set(terminals.map { $0.lowercased() }).subtracting(wanted)
        let isAgent = { (process: RunningProcess) in wanted.contains(process.name.lowercased()) }
        let isTerminal = { (process: RunningProcess) in hosts.contains(process.name.lowercased()) }
        let tree = ProcessTree(processes)
        let agents = processes.filter { isAgent($0) && !tree.hasAncestor($0, where: isAgent) }
        let agentFamilies = agents.map { tree.family(of: $0.pid) }
        let inAnAgent = Set(agentFamilies.joined().map(\.pid))
        let terminalFamilies = processes
            .filter { isTerminal($0) && !tree.hasAncestor($0, where: isTerminal) }
            .map { terminal in (terminal, tree.family(of: terminal.pid).dropFirst().filter { !inAnAgent.contains($0.pid) }) }
        let watched = zip(agents, agentFamilies).map { ($0, Array($1)) } + terminalFamilies.map { ($0.0, Array($0.1)) }
        let elapsed = lastLook.map { now.timeIntervalSince($0) } ?? 0

        var cpuNow: [FrozenProcess: Double] = [:]
        busy = []
        for (root, family) in watched {
            let key = FrozenProcess(pid: root.pid, startedAt: root.startedAt)
            let used = family.reduce(0) { $0 + $1.cpuSeconds }
            cpuNow[key] = used
            guard elapsed > 0, let before = cpuAtLastLook[key], (used - before) / elapsed >= Self.busyShare else { continue }
            busy.append(root.name)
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
