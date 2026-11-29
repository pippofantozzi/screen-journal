import Foundation
import JournalCore

/// The AI Gateway key, in the login Keychain. Saved from Settings; read by `label`, which is the same signed binary,
/// so the command line reads it without a prompt and the key never passes through a file, the journal or a terminal.
enum GatewayKey {
    static let envName = "AI_GATEWAY_API_KEY"
    private static let secret = KeychainSecret(account: envName)

    /// The environment wins, so a developer's key overrides the saved one.
    static func current() -> String? {
        ProcessInfo.processInfo.environment[envName].flatMap { $0.isEmpty ? nil : $0 } ?? read()
    }

    static func read() -> String? { secret.read() }

    static var isSaved: Bool { secret.isSaved }

    static func save(_ key: String) -> Result<Void, LabelError> { secret.save(key) }

    static func remove() { secret.remove() }
}
