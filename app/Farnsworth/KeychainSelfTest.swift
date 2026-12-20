#if DEBUG
import Foundation
import GmailAPI
import Security
import os

/// DEBUG only. Launch with `-FarnsworthKeychainSelfTest` to check, with this build's real
/// signature, that the shared (data-protection) keychain works and that deleting from the login
/// keychain leaves the shared item alone. Uses a throwaway account name, never a real token's.
/// Logs one line under category `push`, then exits.
enum KeychainSelfTest {
    static func runIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains("-FarnsworthKeychainSelfTest") else { return }
        let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "push")
        let shared = KeychainStore.shared
        let login = KeychainStore.login
        let name = "selftest_\(UUID().uuidString)"
        // c1: the non-secret push store writes after-first-unlock, so a locked Mac's extension can
        // read it (GRE-284 step 3). Read the class back from the item itself.
        let stateName = "push_selftest"
        // c1u: an item an older build wrote WhenUnlocked moves to after-first-unlock on its next write
        // through `sharedState`, which updates in place (SecItemUpdate carries the class).
        let upgradeName = "push_selftest_upgrade"
        // c3: the launch re-class (ruling R9) moves an item an older build wrote WhenUnlocked. Its own
        // prefix, unique to this run, so the re-class sees this one item and never a real token.
        let reclassPrefix = "selftest_reclass_\(UUID().uuidString)"
        let reclassName = reclassPrefix + "_item"
        let state = KeychainStore.sharedState
        let afterFirstUnlock = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        let whenUnlocked = kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String

        // Every way out cleans up and exits here, so there is no `defer`. The log names the step
        // only (the letters below); `detail` is for the reader of this file.
        func fail(_ step: String, _ detail: String) -> Never {
            for item in [name, stateName, upgradeName, reclassName] { shared.delete(item) }
            login.delete(name)
            log.notice("push keychain selftest FAIL step=\(step, privacy: .public)")
            exit(0)
        }
        /// Writes `account` the way a build before ruling R9 wrote a token: WhenUnlocked, in the
        /// shared group (no store writes that class there any more).
        func addWhenUnlocked(_ value: String, account: String) -> Bool {
            shared.delete(account)
            let q: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "com.greenwichsteps.farnsworth",
                kSecAttrAccount as String: account,
                kSecUseDataProtectionKeychain as String: true,
                kSecAttrAccessGroup as String: KeychainStore.sharedAccessGroup,
                kSecValueData as String: Data(value.utf8),
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            ]
            return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
        }

        if !shared.set("shared-value", account: name) { fail("a", "shared set returned false") }
        if shared.get(name) != "shared-value" { fail("a", "shared get did not read back") }
        // c2: the token store itself writes after-first-unlock (founder 2026-11-30, ruling R9).
        if shared.accessibleClass(name) != afterFirstUnlock { fail("c2", "token store class is not after-first-unlock") }
        // A shared rewrite updates in place (no delete first); a login rewrite deletes and adds.
        if !shared.set("shared-value-2", account: name) || shared.get(name) != "shared-value-2" {
            fail("a2", "shared rewrite did not read back")
        }
        if !shared.set("shared-value", account: name) || shared.get(name) != "shared-value" {
            fail("a3", "shared second rewrite did not read back")
        }
        if !login.set("login-value", account: name) { fail("b", "login set returned false") }
        if shared.get(name) != "shared-value" { fail("b2", "shared item lost after login set") }
        if !login.set("login-value-2", account: name) || login.get(name) != "login-value-2" {
            fail("b3", "login rewrite did not read back")
        }
        if shared.get(name) != "shared-value" { fail("b4", "shared item changed by a login rewrite") }
        if !state.set("state-value", account: stateName) || state.get(stateName) != "state-value" { fail("c1", "") }
        if state.accessibleClass(stateName) != afterFirstUnlock { fail("c1", "") }
        state.delete(stateName)
        if state.get(stateName) != nil { fail("c1", "") }
        if !addWhenUnlocked("old-class", account: upgradeName) || shared.get(upgradeName) != "old-class" { fail("c1u", "") }
        if state.accessibleClass(upgradeName) != whenUnlocked { fail("c1u", "") }
        if !state.set("new-class", account: upgradeName) || state.get(upgradeName) != "new-class" { fail("c1u", "") }
        if state.accessibleClass(upgradeName) != afterFirstUnlock { fail("c1u", "") }
        state.delete(upgradeName)
        if state.get(upgradeName) != nil { fail("c1u", "") }
        if !addWhenUnlocked("reclass-value", account: reclassName) { fail("c3", "old-class write refused") }
        if shared.accessibleClass(reclassName) != whenUnlocked { fail("c3", "old-class item not WhenUnlocked") }
        if Keychain.reclassTokens(prefix: reclassPrefix) != Keychain.ReclassCounts(moved: 1, already: 0, failed: 0) {
            fail("c3", "re-class did not move exactly one item")
        }
        if shared.accessibleClass(reclassName) != afterFirstUnlock || shared.get(reclassName) != "reclass-value" {
            fail("c3", "re-classed item has the wrong class or value")
        }
        if Keychain.reclassTokens(prefix: reclassPrefix) != Keychain.ReclassCounts(moved: 0, already: 1, failed: 0) {
            fail("c3", "a second re-class was not a no-op")
        }
        shared.delete(reclassName)
        if shared.get(reclassName) != nil { fail("c3", "re-class item left behind") }
        login.delete(name)
        if login.get(name) != nil { fail("c", "login item still present after delete") }
        if shared.get(name) != "shared-value" { fail("d", "shared item lost after login delete") }
        if !shared.accounts(withPrefix: "selftest_").contains(name) { fail("e", "shared listing lacks the item") }
        shared.delete(name); login.delete(name)
        if shared.get(name) != nil || login.get(name) != nil { fail("f", "cleanup left an item") }
        log.notice("push keychain selftest PASS")
        exit(0)
    }
}
#endif
