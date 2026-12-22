import XCTest
import SwiftUI
import AppKit
import MailStore
import GRDB
import Contacts
@testable import FarnsworthUI

@MainActor
final class ContactPhotosTests: XCTestCase {
    private struct FakeFetcher: PhotoFetching {
        let data: Data
        func data(for url: URL) async throws -> Data { data }
    }
    private struct FakeMac: MacContactsReading {
        let contacts: [MacContact]
        func all(withImages: Bool) async -> [MacContact] { contacts }
    }

    private func png(_ color: NSColor, side: Int = 200) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        color.setFill(); NSRect(x: 0, y: 0, width: side, height: side).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    private let granted = AccountServices.scopes(for: .contacts).joined(separator: " ")

    private func makeStore(usable: Bool = true) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "a", email: "a@x.com", enabledServices: "contacts",
                                          grantedScopes: usable ? granted : ""))
        if usable {
            try await s.applyContacts(accountId: "a", source: "contacts", people: [
                ContactPerson(resourceName: "people/1", name: "Ann Lee", emails: ["Ann@X.com"],
                              photoURL: "https://lh3.googleusercontent.com/a=s100", deleted: false)],
                full: true, syncToken: nil, at: Date())
        }
        return s
    }

    private func holder(_ store: MailStore, mac: [MacContact] = [], macOn: Bool = true,
                        dir: URL? = nil, fetcher: (any PhotoFetching)? = nil) -> ContactPhotos {
        let dir = dir ?? FileManager.default.temporaryDirectory.appendingPathComponent("cp-\(UUID())")
        let cache = ContactPhotoCache(directory: dir, fetcher: fetcher ?? FakeFetcher(data: png(.red)))
        return ContactPhotos(store: store, cache: cache, mac: FakeMac(contacts: mac), macEnabled: { macOn })
    }

    private func tempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cp-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func files(_ dir: URL) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
    }

    // MARK: final review

    /// Item 1: a photo file whose contact is gone is deleted at the next reload, not kept forever.
    func testSwitchingContactsOffThenAReloadDeletesThePhotoFile() async throws {
        let s = try await makeStore()
        let dir = tempDir()
        let h = holder(s, dir: dir)
        await h.reload()
        await h.load("ann@x.com")
        XCTAssertEqual(files(dir).count, 1, "the fixture must write the photo")
        try await s.setService(id: "a", .contacts, enabled: false)
        await h.reload()
        XCTAssertTrue(files(dir).isEmpty, "the photo of a contact that is gone must be deleted")
    }

    /// Item 1: a URL another account still references keeps its file.
    func testAPhotoAnotherAccountStillReferencesIsKept() async throws {
        let s = try await makeStore()
        try await s.upsertAccount(Account(id: "b", email: "b@x.com", enabledServices: "contacts", grantedScopes: granted))
        try await s.applyContacts(accountId: "b", source: "contacts", people: [
            ContactPerson(resourceName: "people/9", name: "Ann Lee", emails: ["ann@x.com"],
                          photoURL: "https://lh3.googleusercontent.com/a=s100", deleted: false)],
            full: true, syncToken: nil, at: Date())
        let dir = tempDir()
        let h = holder(s, dir: dir)
        await h.reload()
        await h.load("ann@x.com")
        let before = files(dir)
        XCTAssertEqual(before.count, 1)
        try await s.setService(id: "a", .contacts, enabled: false)
        await h.reload()
        XCTAssertEqual(files(dir), before, "b still references the photo")
        XCTAssertNotNil(h.images["ann@x.com"])
    }

    /// Item 1: the launch sweep keeps what a usable account's contacts reference and nothing else.
    func testTheLaunchSweepDeletesFilesNoUsableContactReferences() async throws {
        let s = try await makeStore()
        let dir = tempDir()
        let cache = ContactPhotoCache(directory: dir, fetcher: FakeFetcher(data: png(.red)))
        _ = await cache.imageData(for: "https://lh3.googleusercontent.com/a=s100")
        _ = await cache.imageData(for: "https://lh3.googleusercontent.com/gone=s100")
        XCTAssertEqual(files(dir).count, 2)
        await ContactPhotos.sweep(store: s, cache: cache)
        XCTAssertEqual(files(dir), [ContactPhotoCache.fileName(for: "https://lh3.googleusercontent.com/a=s100")])
    }

    /// GRE-563: a reload fetches and decodes nothing; names never wait on photos.
    func testAReloadFetchesNoPhotoAndPublishesTheNames() async throws {
        let s = try await makeStore()
        let gate = GatedFetcher(data: png(.red))
        let h = holder(s, dir: tempDir(), fetcher: gate)
        let reload = Task { await h.reload() }
        let deadline = Date().addingTimeInterval(10)
        while h.publishCount == 0 && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        await reload.value   // returns with the fetcher still closed: it never fetched
        XCTAssertEqual(h.names["ann@x.com"], "Ann Lee")
        XCTAssertNotNil(h.resolved["ann@x.com"])
        XCTAssertTrue(h.images.isEmpty, "nothing is decoded until an avatar asks")
        let load = Task { await h.load("Ann@X.com") }
        gate.release()
        await load.value
        XCTAssertNotNil(h.images["ann@x.com"])
    }

    /// GRE-563: only the photos asked for are fetched, with no cap on how many contacts have one, and
    /// at most `decodedLimit` stay decoded, the least recently shown going first.
    func testOnlyShownPhotosAreDecodedAndTheLeastRecentlyShownGoFirst() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "a", email: "a@x.com", enabledServices: "contacts", grantedScopes: granted))
        try await s.applyContacts(accountId: "a", source: "otherContacts", people: [
            ContactPerson(resourceName: "otherContacts/1", name: "O", emails: ["o@x.com"],
                          photoURL: "https://lh3.googleusercontent.com/o.png", deleted: false)],
            full: true, syncToken: nil, at: Date())
        let limit = ContactPhotos.decodedLimit
        var mac: [MacContact] = []
        for i in 0...limit {
            let color = NSColor(deviceRed: CGFloat(i % 256) / 255, green: CGFloat(i / 256) / 255, blue: 0, alpha: 1)
            mac.append(MacContact(name: nil, emails: ["m\(i)@x.com"], imageData: png(color, side: 2)))
        }
        let fetcher = CountingFetcher(data: png(.red))
        let h = holder(s, mac: mac, dir: tempDir(), fetcher: fetcher)
        await h.reload()
        XCTAssertTrue(h.images.isEmpty)
        XCTAssertEqual(fetcher.urls, [], "nothing is fetched until shown")

        await h.load("o@x.com")
        XCTAssertNotNil(h.images["o@x.com"], "the lowest-ranked source still gets its photo")
        XCTAssertEqual(fetcher.urls, ["https://lh3.googleusercontent.com/o.png"])
        for i in 0..<limit { await h.load("m\(i)@x.com") }
        XCTAssertEqual(h.images.count, limit)
        XCTAssertNil(h.images["o@x.com"], "the least recently shown went first")
        await h.load("m0@x.com")                 // shown again: now the most recent
        await h.load("m\(limit)@x.com")
        XCTAssertNotNil(h.images["m0@x.com"])
        XCTAssertNil(h.images["m1@x.com"])
        XCTAssertEqual(h.images.count, limit)
    }

    /// GRE-563: a reload that changes a shown contact's photo shows the new one; one whose photo went
    /// shows the letter again. The avatar asked once and does not ask again.
    func testAReloadRedecodesAShownPhotoThatChangedAndDropsOneThatWent() async throws {
        let s = try await makeStore()
        let blue = MacContact(name: "Ann", emails: ["ann@x.com"], imageData: png(.blue))
        let source = SwitchingMac(contacts: [])
        let h = ContactPhotos(store: s, cache: ContactPhotoCache(directory: tempDir(), fetcher: FakeFetcher(data: png(.red))),
                              mac: source, macEnabled: { true })
        await h.reload()
        await h.load("ann@x.com")
        let red = try XCTUnwrap(h.images["ann@x.com"])
        source.contacts = [blue]                 // the Mac's photo now wins
        await h.reload()
        let now = try XCTUnwrap(h.images["ann@x.com"], "a changed photo is shown again without asking")
        XCTAssertFalse(now === red)
        try await s.setService(id: "a", .contacts, enabled: false)
        source.contacts = []
        await h.reload()
        XCTAssertNil(h.images["ann@x.com"])
    }

    /// Item 6: suggestions never read Mac thumbnails; the photo path still does.
    func testSuggestionsReadMacContactsWithoutThumbnails() async throws {
        let s = try await makeStore()
        let mac = RecordingMac()
        let h = ContactPhotos(store: s, cache: ContactPhotoCache(directory: tempDir(), fetcher: FakeFetcher(data: png(.red))),
                              mac: mac, macEnabled: { true })
        _ = await h.resolvedForSuggestions(accountId: "a")
        XCTAssertEqual(mac.asked, [false])
        await h.reload()
        XCTAssertEqual(mac.asked, [false, true])
        XCTAssertFalse(LiveMacContactsReader.keys(withImages: false).contains(CNContactThumbnailImageDataKey))
        XCTAssertTrue(LiveMacContactsReader.keys(withImages: true).contains(CNContactThumbnailImageDataKey))
    }

    private final class RecordingMac: MacContactsReading, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [Bool] = []
        var asked: [Bool] { lock.withLock { log } }
        func all(withImages: Bool) async -> [MacContact] { lock.withLock { log.append(withImages) }; return [] }
    }

    private final class CountingFetcher: PhotoFetching, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [String] = []
        let data: Data
        init(data: Data) { self.data = data }
        var urls: [String] { lock.withLock { log } }
        func data(for url: URL) async throws -> Data { lock.withLock { log.append(url.absoluteString) }; return data }
    }

    /// Holds every fetch until released.
    private final class GatedFetcher: PhotoFetching, @unchecked Sendable {
        private let lock = NSLock()
        private var released = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        let data: Data
        init(data: Data) { self.data = data }
        func data(for url: URL) async throws -> Data {
            await withCheckedContinuation { c in
                let go = lock.withLock { () -> Bool in
                    if released { return true }
                    waiting.append(c); return false
                }
                if go { c.resume() }
            }
            return data
        }
        func release() {
            let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                released = true; defer { waiting = [] }; return waiting
            }
            all.forEach { $0.resume() }
        }
    }

    func testReloadKeysByLowercasedAddressAndPublishesOnce() async throws {
        let h = holder(try await makeStore())
        await h.reload()
        await h.load("Ann@X.com")
        XCTAssertNotNil(h.images["ann@x.com"])
        XCTAssertEqual(h.names["ann@x.com"], "Ann Lee")
        XCTAssertEqual(h.resolved["ann@x.com"]?.address, "ann@x.com")
        XCTAssertEqual(h.publishCount, 1)
        XCTAssertLessThanOrEqual(try XCTUnwrap(h.images["ann@x.com"]).size.width, 96)
    }

    func testAnUnusableAccountContributesNothing() async throws {
        let s = try await makeStore()
        // Account b is usable while its rows are written, then made unusable WITHOUT deleting them
        // (upsertAccount only writes the account row; setGrantedScopes and setService delete rows).
        try await s.upsertAccount(Account(id: "b", email: "b@x.com", enabledServices: "contacts", grantedScopes: granted))
        try await s.applyContacts(accountId: "b", source: "contacts", people: [
            ContactPerson(resourceName: "people/2", name: "Bob Ray", emails: ["bob@x.com"],
                          photoURL: "https://lh3.googleusercontent.com/b=s100", deleted: false)],
            full: true, syncToken: nil, at: Date())
        try await s.upsertAccount(Account(id: "b", email: "b@x.com", enabledServices: "contacts", grantedScopes: ""))
        let rows = try await s.contacts(accountIds: ["b"])
        XCTAssertEqual(rows.count, 1, "the fixture must keep b's rows")
        let h = holder(s)
        await h.reload()
        await h.load("bob@x.com")
        XCTAssertEqual(Set(h.names.keys), ["ann@x.com"])
        XCTAssertNil(h.images["bob@x.com"])
        let none = holder(try await makeStore(usable: false))
        await none.reload()
        XCTAssertTrue(none.images.isEmpty); XCTAssertTrue(none.names.isEmpty)
    }

    func testAStoreThatFailsKeepsThePreviousBook() async throws {
        let queue = try DatabaseQueue()
        let s = try MailStore(queue)
        try await s.upsertAccount(Account(id: "a", email: "a@x.com", enabledServices: "contacts", grantedScopes: granted))
        try await s.applyContacts(accountId: "a", source: "contacts", people: [
            ContactPerson(resourceName: "people/1", name: "Ann Lee", emails: ["ann@x.com"],
                          photoURL: "https://lh3.googleusercontent.com/a=s100", deleted: false)],
            full: true, syncToken: nil, at: Date())
        let h = holder(s)
        await h.reload()
        await h.load("ann@x.com")
        XCTAssertNotNil(h.images["ann@x.com"])
        try queue.close()
        await h.reload()
        XCTAssertNotNil(h.images["ann@x.com"], "a failed read must not blank the photos")
        XCTAssertEqual(h.names["ann@x.com"], "Ann Lee")
        XCTAssertEqual(h.publishCount, 1, "a failed reload publishes nothing")
    }

    func testMacContactsAreIgnoredWhenSwitchedOffAndWinWhenOn() async throws {
        let s = try await makeStore()
        let mac = [MacContact(name: "Annie", emails: ["ann@x.com"], imageData: png(.blue))]
        let off = holder(s, mac: mac, macOn: false)
        await off.reload()
        XCTAssertEqual(off.names["ann@x.com"], "Ann Lee")
        let on = holder(s, mac: mac, macOn: true)
        await on.reload()
        XCTAssertEqual(on.names["ann@x.com"], "Annie")
        if case .macImage? = on.resolved["ann@x.com"]?.photo {} else { XCTFail("Mac photo must win") }
        await on.load("ann@x.com")
        XCTAssertNotNil(on.images["ann@x.com"])
    }

    func testTheNewestReloadWins() async throws {
        let s = try await makeStore()
        let first = [MacContact(name: "Old", emails: ["ann@x.com"], imageData: nil)]
        let second = [MacContact(name: "New", emails: ["ann@x.com"], imageData: nil)]
        let source = SwitchingMac(contacts: first)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cp-\(UUID())")
        let h = ContactPhotos(store: s, cache: ContactPhotoCache(directory: dir, fetcher: FakeFetcher(data: png(.red))),
                              mac: source, macEnabled: { true })
        await h.reload()
        XCTAssertEqual(h.names["ann@x.com"], "Old")
        source.contacts = second
        async let a: Void = h.reload()
        async let b: Void = h.reload()
        _ = await (a, b)
        XCTAssertEqual(h.publishCount, 2, "of the two concurrent reloads only the newest publishes")
        XCTAssertEqual(h.names["ann@x.com"], "New")
    }

    private final class SwitchingMac: MacContactsReading, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [MacContact]
        init(contacts: [MacContact]) { stored = contacts }
        var contacts: [MacContact] {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
        func all(withImages: Bool) async -> [MacContact] { contacts }
    }

    // MARK: render

    private func ink<V: View>(_ view: V) throws -> (ink: Int, size: CGSize) {
        let host = NSHostingView(rootView: view.padding(10).background(Color.white))
        host.frame = NSRect(x: 0, y: 0, width: 120, height: 120)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        var blue = 0
        for y in 0 ..< rep.pixelsHigh { for x in 0 ..< rep.pixelsWide {
            if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
               c.blueComponent > 0.8, c.redComponent < 0.3 { blue += 1 }
        } }
        let fit = NSHostingView(rootView: view).fittingSize
        return (blue, fit)
    }

    func testSenderAvatarDrawsThePhotoAtTheSameSize() async throws {
        let s = try await makeStore()
        let h = holder(s, mac: [MacContact(name: "Ann", emails: ["ann@x.com"], imageData: png(.blue))])
        await h.reload()
        await h.load("ann@x.com")
        let plain = try ink(SenderAvatar(name: "Ann", address: "ann@x.com"))
        let withPhoto = try ink(SenderAvatar(name: "Ann", address: "Ann@X.com").environment(\.contactPhotos, h))
        XCTAssertEqual(plain.size, CGSize(width: 36, height: 36))
        XCTAssertEqual(withPhoto.size, CGSize(width: 36, height: 36))
        XCTAssertGreaterThan(withPhoto.ink, plain.ink + 300, "the photo must draw")
        let other = try ink(SenderAvatar(name: "Bob", address: "bob@x.com").environment(\.contactPhotos, h))
        XCTAssertEqual(other.ink, try ink(SenderAvatar(name: "Bob", address: "bob@x.com")).ink,
                       "an address with no photo looks as before")
    }

    /// GRE-563: the avatar is what asks for its photo. Without this link nothing would ever decode.
    func testAnAvatarOnScreenLoadsItsOwnPhoto() async throws {
        let s = try await makeStore()
        let h = holder(s, mac: [MacContact(name: "Ann", emails: ["ann@x.com"], imageData: png(.blue))])
        await h.reload()
        XCTAssertNil(h.images["ann@x.com"])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 80, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: SenderAvatar(name: "Ann", address: "Ann@X.com")
            .environment(\.contactPhotos, h))
        window.contentView?.layoutSubtreeIfNeeded()
        let deadline = Date().addingTimeInterval(3)
        while h.images["ann@x.com"] == nil && Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(h.images["ann@x.com"], "the avatar did not ask for its photo")
        window.contentView = nil
    }

    // MARK: suggestions (GRE-381 task 7)

    func testResolvedForSuggestionsMergesOnlyThatAccountsContactsPlusMac() async throws {
        let s = try await makeStore()
        try await s.upsertAccount(Account(id: "b", email: "b@x.com", enabledServices: "contacts", grantedScopes: granted))
        try await s.applyContacts(accountId: "b", source: "contacts", people: [
            ContactPerson(resourceName: "people/2", name: "Bob Ray", emails: ["bob@x.com"], photoURL: nil, deleted: false)],
            full: true, syncToken: nil, at: Date())
        let h = holder(s, mac: [MacContact(name: "Mac Mo", emails: ["mo@x.com"], imageData: nil)])
        let forA = await h.resolvedForSuggestions(accountId: "a")
        XCTAssertEqual(Set(forA.map(\.address)), ["ann@x.com", "mo@x.com"], "never another account's contacts")
        XCTAssertEqual(forA.first { $0.address == "ann@x.com" }?.name, "Ann Lee")
        let forB = await h.resolvedForSuggestions(accountId: "b")
        XCTAssertEqual(Set(forB.map(\.address)), ["bob@x.com", "mo@x.com"])
    }

    func testResolvedForSuggestionsSkipsAnUnusableAccountAndAMacThatIsOff() async throws {
        let s = try await makeStore(usable: false)
        let h = holder(s, mac: [MacContact(name: "Mac Mo", emails: ["mo@x.com"], imageData: nil)], macOn: false)
        let none = await h.resolvedForSuggestions(accountId: "a")
        XCTAssertEqual(none, [])
        let on = holder(s, mac: [MacContact(name: "Mac Mo", emails: ["mo@x.com"], imageData: nil)])
        let mac = await on.resolvedForSuggestions(accountId: "a")
        XCTAssertEqual(mac.map(\.address), ["mo@x.com"], "Mac contacts do not need the account")
    }

    private func listInk(photos: ContactPhotos?) throws -> Int {
        let item = RecipientSuggestion(completion: "Ann <ann@x.com>, ", title: "Ann", detail: "ann@x.com")
        let list = SuggestionList(items: [item], highlighted: nil, palette: .light, photos: photos, choose: { _ in })
        let host = NSHostingView(rootView: list)
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 60)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        var blue = 0
        for y in 0 ..< rep.pixelsHigh { for x in 0 ..< rep.pixelsWide {
            if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
               c.blueComponent > 0.8, c.redComponent < 0.3 { blue += 1 }
        } }
        return blue
    }

    func testASuggestionRowDrawsThePhotoAt16Points() async throws {
        let h = holder(try await makeStore(), mac: [MacContact(name: "Ann", emails: ["ann@x.com"], imageData: png(.blue))])
        await h.reload()
        await h.load("ann@x.com")
        let withPhoto = try listInk(photos: h)
        let without = try listInk(photos: nil)
        XCTAssertGreaterThan(withPhoto, without + 60, "the photo must draw in the row")
        XCTAssertLessThan(withPhoto, 16 * 16 * 4 + 200, "and no bigger than 16 pt (2x pixels)")
    }
}
