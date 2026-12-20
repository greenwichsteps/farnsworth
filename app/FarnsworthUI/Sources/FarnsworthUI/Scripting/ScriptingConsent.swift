import FarnsworthScripting
import Foundation
import Observation

/// Where the scripting permission switches live. The app's adapter is the keychain, so no other program
/// (a script, a defaults write, a file edit) can turn a level on. Level `.open` is always on; setting it
/// is a no-op that returns true. A failed read means off.
public protocol ScriptingSwitchStore: Sendable {
    func isOn(_ level: ScriptLevel) -> Bool
    @discardableResult func set(_ level: ScriptLevel, on: Bool) -> Bool
}

/// Proves the person at the keyboard is there (Touch ID, Apple Watch or the account password).
public protocol DeviceOwnerAuthenticating: Sendable {
    func authenticate(reason: String) async -> Bool
}

/// Previews and defaults: everything above `.open` is off and cannot be turned on.
public struct NoScriptingSwitches: ScriptingSwitchStore {
    public init() {}
    public func isOn(_ level: ScriptLevel) -> Bool { level == .open }
    @discardableResult public func set(_ level: ScriptLevel, on: Bool) -> Bool { level == .open }
}

/// Previews and tests: nobody is there to prove anything, so the answer is always no.
public struct NoDeviceOwnerAuth: DeviceOwnerAuthenticating {
    public init() {}
    public func authenticate(reason: String) async -> Bool { false }
}

/// The two permission switches for scripting levels 2 and 3. One owner of the fact: the store. The
/// stored properties only drive the Settings UI; `allows` re-reads the store on every call, so a change
/// made in another window counts at once.
@MainActor @Observable
public final class ScriptingConsent {
    public private(set) var readOrganize: Bool
    public private(set) var send: Bool

    @ObservationIgnored private let store: any ScriptingSwitchStore
    @ObservationIgnored private let auth: any DeviceOwnerAuthenticating

    public init(store: any ScriptingSwitchStore, auth: any DeviceOwnerAuthenticating) {
        self.store = store
        self.auth = auth
        self.readOrganize = store.isOn(.readOrganize)
        self.send = store.isOn(.send)
    }

    public func setReadOrganize(_ on: Bool) {
        store.set(.readOrganize, on: on)
        readOrganize = store.isOn(.readOrganize)
    }

    /// Turning sending ON asks the device owner first; if they decline the switch stays off and nothing
    /// is written. Turning it off needs no proof.
    public func setSend(_ on: Bool) async {
        if on {
            let ok = await auth.authenticate(reason: "Allow other programs on this Mac to send mail from Farnsworth.")
            guard ok else {
                send = store.isOn(.send)
                return
            }
        }
        store.set(.send, on: on)
        send = store.isOn(.send)
    }

    /// Whether requests at `level` may run right now, read from the store, never from cached state.
    public func allows(_ level: ScriptLevel) -> Bool {
        let now = store.isOn(level)
        if level == .readOrganize { readOrganize = now }
        if level == .send { send = now }
        return now
    }
}
