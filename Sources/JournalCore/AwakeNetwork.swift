import Foundation

public struct NetworkObservation: Equatable, Sendable {
    public var online: Bool
    public var wifiOn: Bool
    /// The Wi-Fi network joined now; nil when none, or when macOS withholds names (no Location access).
    public var network: String?
    /// Whether the home network `homeToLookFor` named was listened for.
    public var lookedForHome: Bool
    /// How strongly it was heard, in dBm; nil when out of range.
    public var homeSignal: Int?

    public init(online: Bool, wifiOn: Bool = true, network: String? = nil, lookedForHome: Bool = false, homeSignal: Int? = nil) {
        self.online = online
        self.wifiOn = wifiOn
        self.network = network
        self.lookedForHome = lookedForHome || homeSignal != nil
        self.homeSignal = homeSignal
    }
}

public enum NetworkAction: Equatable, Sendable {
    case joinHotspot
    case returnHome(String)
    case nudgeAgents
}

/// Keeps a session online: falls back to her phone's hotspot when Wi-Fi drops, returns to the Wi-Fi she left
/// once it is back in range, and says when agents that stalled on a long outage should be nudged.
public struct NetworkHandoff: Equatable, Sendable {
    public static let offlineBeforeJoining: TimeInterval = 20
    public static let betweenJoinAttempts: TimeInterval = 30
    public static let betweenHomeLooks: TimeInterval = 60
    public static let homeSignalFloor = -70
    /// Home dropped again this soon after returning: its internet is down, so stay on the hotspot for a while.
    public static let homeProvesItselfWithin: TimeInterval = 120
    public static let homeDistrust: TimeInterval = 15 * 60
    public static let outageWorthANudge: TimeInterval = 90

    private var offlineSince: Date?
    private var home: String?
    private var lastJoinAttempt: Date?
    private var lastHomeLook: Date?
    private var returnedHomeAt: Date?
    private var homeDistrustedUntil: Date?
    private var hotspotSince: Date?
    private var hotspotTotal: TimeInterval = 0
    public private(set) var drops = 0

    public init() {}

    /// A phone writes its name with a curly apostrophe; people type a straight one.
    public static func sameNetwork(_ a: String, _ b: String) -> Bool {
        let plain = { (name: String) in name.replacingOccurrences(of: "’", with: "'").trimmingCharacters(in: .whitespaces) }
        return !plain(a).isEmpty && plain(a) == plain(b)
    }

    public func hotspotTime(at now: Date) -> TimeInterval {
        hotspotTotal + (hotspotSince.map { now.timeIntervalSince($0) } ?? 0)
    }

    /// The home network to listen for before the next `observe`, when on the hotspot and a look is due.
    public func homeToLookFor(at now: Date) -> String? {
        guard hotspotSince != nil, let home else { return nil }
        if let homeDistrustedUntil, now < homeDistrustedUntil { return nil }
        if let lastHomeLook, now.timeIntervalSince(lastHomeLook) < Self.betweenHomeLooks { return nil }
        return home
    }

    public mutating func observe(_ seen: NetworkObservation, hotspot: String, now: Date) -> [NetworkAction] {
        let onHotspot = seen.network.map { Self.sameNetwork($0, hotspot) } ?? false
        track(onHotspot: onHotspot, now: now)
        if let network = seen.network, !onHotspot { home = network }

        guard seen.online else { return whileOffline(seen, hotspot: hotspot, now: now) }

        var actions: [NetworkAction] = []
        if let offlineSince, now.timeIntervalSince(offlineSince) >= Self.outageWorthANudge {
            actions.append(.nudgeAgents)
        }
        offlineSince = nil

        if onHotspot, seen.lookedForHome {
            lastHomeLook = now
            if let home, let signal = seen.homeSignal, signal >= Self.homeSignalFloor {
                returnedHomeAt = now
                actions.append(.returnHome(home))
            }
        }
        return actions
    }

    private mutating func whileOffline(_ seen: NetworkObservation, hotspot: String, now: Date) -> [NetworkAction] {
        if offlineSince == nil {
            offlineSince = now
            drops += 1
            if let returnedHomeAt, now.timeIntervalSince(returnedHomeAt) < Self.homeProvesItselfWithin {
                homeDistrustedUntil = now.addingTimeInterval(Self.homeDistrust)
            }
        }
        guard let offlineSince, seen.wifiOn, !hotspot.trimmingCharacters(in: .whitespaces).isEmpty,
              now.timeIntervalSince(offlineSince) >= Self.offlineBeforeJoining
        else { return [] }
        if let lastJoinAttempt, now.timeIntervalSince(lastJoinAttempt) < Self.betweenJoinAttempts { return [] }
        lastJoinAttempt = now
        return [.joinHotspot]
    }

    private mutating func track(onHotspot: Bool, now: Date) {
        if onHotspot, hotspotSince == nil {
            hotspotSince = now
        } else if !onHotspot, let since = hotspotSince {
            hotspotTotal += now.timeIntervalSince(since)
            hotspotSince = nil
        }
    }
}

/// tmux panes she marked to be told `continue` once the network is back.
public enum TmuxNudge {
    public static let mark = "@screen-journal-nudge"
    public static let listFormat = "#{pane_id} #{\(mark)}"
    public static let word = "continue"

    /// The pane ids marked `on`, from `tmux list-panes -a -F listFormat`.
    public static func markedPanes(in listing: String) -> [String] {
        listing.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: " ")
            guard fields.count == 2, fields[0].hasPrefix("%"), fields[1] == "on" else { return nil }
            return String(fields[0])
        }
    }
}
