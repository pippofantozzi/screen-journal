import CoreLocation
import CoreWLAN
import Foundation
import JournalCore
import Network
import Observation
import UserNotifications

/// Whether the Mac has a route to the internet, and whether that route is metered (a phone's hotspot).
final class NetworkPath: @unchecked Sendable {
    static let shared = NetworkPath()

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var online = true
    private var expensive = false
    private var onChange: (@Sendable () -> Void)?

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let listener = self.lock.withLock {
                self.online = path.status == .satisfied
                self.expensive = path.isExpensive
                return self.onChange
            }
            listener?()
        }
        monitor.start(queue: DispatchQueue(label: "ScreenJournal.NetworkPath", qos: .utility))
    }

    var isOnline: Bool { lock.withLock { online } }
    var isExpensive: Bool { lock.withLock { expensive } }

    func listen(_ onChange: @escaping @Sendable () -> Void) {
        lock.withLock { self.onChange = onChange }
    }
}

struct WiFiError: Error, Sendable {
    let message: String
}

/// Thin adapter over CoreWLAN. macOS withholds network names unless Location access is granted.
enum WiFi {
    private static var interface: CWInterface? { CWWiFiClient.shared().interface() }

    static func isOn() -> Bool {
        interface?.powerOn() ?? false
    }

    static func currentNetwork() -> String? {
        interface?.ssid()
    }

    /// How strongly the named network is heard right now, in dBm; nil when out of range.
    static func signal(of name: String) -> Int? {
        strongest(named: name)?.rssiValue
    }

    static func join(_ name: String, password: String) -> Result<Void, WiFiError> {
        guard let interface else { return .failure(WiFiError(message: "No Wi-Fi interface.")) }
        guard let network = strongest(named: name) else { return .failure(WiFiError(message: "\(name) is not in range.")) }
        do {
            try interface.associate(to: network, password: password)
            return .success(())
        } catch {
            return .failure(WiFiError(message: error.localizedDescription))
        }
    }

    /// Back to a network the Mac already knows. Asks for it by name; failing that, leaves the current network
    /// so macOS joins the best one it remembers.
    static func rejoinKnown(_ name: String) {
        guard let interface, let device = interface.interfaceName else { return }
        let asked = Command.run("/usr/sbin/networksetup", ["-setairportnetwork", device, name], timeout: 20)
        let refused = !asked.succeeded || !asked.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if refused { interface.disassociate() }
    }

    /// A phone names itself with a curly apostrophe, so both spellings are asked for.
    private static func strongest(named name: String) -> CWNetwork? {
        guard let interface else { return nil }
        let spellings = Set([name, name.replacingOccurrences(of: "'", with: "’"), name.replacingOccurrences(of: "’", with: "'")])
        return spellings
            .flatMap { (try? interface.scanForNetworks(withName: $0)) ?? [] }
            .max { $0.rssiValue < $1.rssiValue }
    }
}

enum HotspotPassword {
    static let secret = KeychainSecret(account: "AWAKE_HOTSPOT_PASSWORD")
}

/// Location access, which macOS requires before it tells an app the name of the Wi-Fi network.
@MainActor
@Observable
final class LocationAccess: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private(set) var isGranted = false

    override init() {
        super.init()
        manager.delegate = self
        isGranted = Self.grants(manager.authorizationStatus)
    }

    func request() {
        manager.requestWhenInUseAuthorization()
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let granted = Self.grants(manager.authorizationStatus)
        Task { @MainActor in self.isGranted = granted }
    }

    private nonisolated static func grants(_ status: CLAuthorizationStatus) -> Bool {
        status == .authorizedAlways || status == .authorized
    }
}

/// tmux panes marked with `ScreenJournal awake nudge on` are told to continue after a long outage.
enum Tmux {
    private static let path = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    static func mark(pane: String, on: Bool) -> Bool {
        guard let path else { return false }
        let arguments = on
            ? ["set-option", "-p", "-t", pane, TmuxNudge.mark, "on"]
            : ["set-option", "-p", "-u", "-t", pane, TmuxNudge.mark]
        return Command.run(path, arguments, timeout: 5).succeeded
    }

    static func nudgeMarkedPanes() {
        guard let path else { return }
        let listing = Command.run(path, ["list-panes", "-a", "-F", TmuxNudge.listFormat], timeout: 5)
        guard listing.succeeded else { return }
        for pane in TmuxNudge.markedPanes(in: listing.stdout) {
            _ = Command.run(path, ["send-keys", "-t", pane, "-l", TmuxNudge.word], timeout: 5)
            _ = Command.run(path, ["send-keys", "-t", pane, "Enter"], timeout: 5)
        }
    }
}

enum Notifier {
    /// Only a bundled app may post; a bare development binary has no notification identity.
    static func post(title: String, body: String) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}
