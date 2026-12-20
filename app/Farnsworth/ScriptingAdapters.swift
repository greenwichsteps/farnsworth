// GRE-655: the app's side of the scripting permission switches. App target only (the notification
// extension compiles app/Shared and needs neither).

import FarnsworthScripting
import FarnsworthUI
import GmailAPI
import LocalAuthentication

/// The switches live in the shared data-protection keychain, never UserDefaults: a script can write
/// defaults, but it cannot write this app's keychain items. A failed read is off.
struct KeychainScriptingSwitches: ScriptingSwitchStore {
    private static func key(_ level: ScriptLevel) -> String? {
        switch level {
        case .open: return nil
        case .readOrganize: return "scripting.readOrganize"
        case .send: return "scripting.send"
        }
    }

    func isOn(_ level: ScriptLevel) -> Bool {
        guard let key = Self.key(level) else { return true }
        return KeychainStore.shared.get(key) == "1"
    }

    @discardableResult func set(_ level: ScriptLevel, on: Bool) -> Bool {
        guard let key = Self.key(level) else { return true }
        if on { return KeychainStore.shared.set("1", account: key) }
        KeychainStore.shared.delete(key)
        return true
    }
}

/// Touch ID, Apple Watch or the account password. Any error (no hardware, cancel, lockout) is false.
struct LocalDeviceOwnerAuth: DeviceOwnerAuthenticating {
    func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch {
            return false
        }
    }
}
