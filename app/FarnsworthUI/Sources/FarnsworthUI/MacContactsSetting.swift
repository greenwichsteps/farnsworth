import Foundation
import Contacts
import Observation

public enum MacContactsStatus: Sendable { case notDetermined, authorized, denied }

public protocol MacContactsAccess: Sendable {
    func status() -> MacContactsStatus
    func request() async -> Bool
}

public struct LiveMacContactsAccess: MacContactsAccess {
    public init() {}
    public func status() -> MacContactsStatus {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .notDetermined: .notDetermined
        case .authorized: .authorized
        // `.restricted`, `.denied`, and anything newer (`.limited` is not documented for macOS 15).
        default: .denied
        }
    }
    public func request() async -> Bool {
        (try? await CNContactStore().requestAccess(for: .contacts)) ?? false
    }
}

/// "Contacts on this Mac" (GRE-383): one switch for every account, off by default. On only while the
/// user wants it AND macOS allows it. Reading the contacts is Part 2.
@MainActor @Observable
public final class MacContactsSetting {
    nonisolated static let key = "macContactsEnabled"
    private let access: any MacContactsAccess
    private let defaults: UserDefaults
    public private(set) var isOn: Bool
    public private(set) var note: String?

    /// Posted on `NotificationCenter.default` after every change of the switch (GRE-381). The switch
    /// is drawn in three places (General, Add Account, onboarding), so the photos learn of it from the
    /// setting itself rather than from each view; `ContactsLoop` reloads on it.
    public static let didChange = Notification.Name("FarnsworthMacContactsSettingDidChange")

    public init(access: any MacContactsAccess = LiveMacContactsAccess(), defaults: UserDefaults = .standard) {
        self.access = access; self.defaults = defaults
        isOn = Self.isEnabled(access: access, defaults: defaults)
    }

    /// The CURRENT answer, read fresh each time: what the photos ask at every reload, so a switch
    /// flipped in another window, or access withdrawn in System Settings, is never seen stale.
    public nonisolated static func isEnabled(access: any MacContactsAccess = LiveMacContactsAccess(),
                                             defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key) && access.status() == .authorized
    }

    public func setOn(_ on: Bool) async {
        defer { NotificationCenter.default.post(name: Self.didChange, object: nil) }
        guard on else { isOn = false; note = nil; defaults.set(false, forKey: Self.key); return }
        let allowed: Bool
        switch access.status() {
        case .authorized: allowed = true
        case .notDetermined: allowed = await access.request()
        case .denied: allowed = false
        }
        isOn = allowed
        note = allowed ? nil : "Allow Farnsworth in System Settings > Privacy & Security > Contacts."
        defaults.set(allowed, forKey: Self.key)
    }
}
