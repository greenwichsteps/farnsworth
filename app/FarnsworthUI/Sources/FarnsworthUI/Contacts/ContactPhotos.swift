import SwiftUI
import AppKit
import ImageIO
import MailStore

/// The address book the views read (GRE-381): lowercased address to a merged name, and to a decoded
/// photo once a view has asked for it. A reload builds the book off the main actor and publishes the
/// names and where each photo comes from; it decodes nothing. A photo is fetched (or read from the
/// disk cache) and decoded only when an avatar showing that address appears (`load`), and at most
/// `decodedLimit` stay decoded, least recently shown first out (GRE-563: memory no longer grows with
/// the size of the address book, so there is no cap on how many contacts can have a photo).
@MainActor @Observable public final class ContactPhotos {
    /// Decoded photos of the addresses avatars have asked for, at most `decodedLimit`.
    public private(set) var images: [String: NSImage] = [:]
    public private(set) var names: [String: String] = [:]
    public private(set) var resolved: [String: ResolvedContact] = [:]
    /// The accounts whose contacts the published book was built from: when the usable set differs,
    /// the book is stale (an account removed, a grant lost) and `ContactsLoop` reloads.
    @ObservationIgnored public private(set) var builtAccounts: Set<String>?
    /// Test hook: how many reloads published. A reload publishes at most once.
    @ObservationIgnored private(set) var publishCount = 0
    /// Where each address's photo comes from, in the published book.
    @ObservationIgnored private var sources: [String: ContactPhoto] = [:]
    /// `images`' keys, least recently shown first.
    @ObservationIgnored private var recent: [String] = []
    @ObservationIgnored private var loading: Set<String> = []

    @ObservationIgnored private let store: MailStore
    @ObservationIgnored private let cache: ContactPhotoCache
    @ObservationIgnored private let mac: any MacContactsReading
    @ObservationIgnored private let macEnabled: () -> Bool
    @ObservationIgnored private var generation = 0

    /// Photos are drawn at 36 pt; 96 px covers 2x with room.
    nonisolated static let photoPixels = 96
    /// How many decoded photos are kept (~37 KB each, so ~18 MB at most): far more than one window
    /// shows at once, so an avatar on screen is not evicted under itself.
    nonisolated static let decodedLimit = 500

    public init(store: MailStore, cache: ContactPhotoCache, mac: any MacContactsReading,
                macEnabled: @escaping () -> Bool) {
        self.store = store; self.cache = cache; self.mac = mac; self.macEnabled = macEnabled
    }

    /// Rebuild off the main thread: read contacts for usable accounts, read Mac contacts when enabled,
    /// merge, and publish the names and photo sources. A decoded photo whose source went is dropped;
    /// one whose source changed is decoded again from the new one. Then delete cached photo files the
    /// book no longer references. The newest reload wins: an older one that finishes late publishes
    /// nothing.
    public func reload() async {
        generation += 1
        let mine = generation
        let useMac = macEnabled()
        // Before the store read: a photo file written after this may belong to a newer book.
        let cutoff = Date()
        let (store, cache, mac) = (store, cache, mac)
        let book = await Task.detached(priority: .utility) {
            await Self.readBook(store: store, mac: mac, useMac: useMac)
        }.value
        // A store that cannot be read keeps the previous book rather than blanking every photo.
        guard mine == generation, let book else { return }
        names = book.names
        resolved = book.merged
        builtAccounts = book.accounts
        publishCount += 1
        let previous = sources
        sources = book.merged.compactMapValues(\.photo)
        let changed = images.keys.filter { sources[$0] != previous[$0] }
        for key in changed { drop(key) }
        // Photos on screen whose contact changed photo: shown again from the new one. Their avatars
        // asked once and will not ask again.
        for key in changed where sources[key] != nil { await load(key) }
        guard mine == generation else { return }
        await cache.prune(keeping: book.urls, writtenBefore: cutoff)
    }

    /// The photo for `address`, fetched or read from disk and decoded off the main actor, then
    /// published in `images`. Called by an avatar as it appears; nothing when the address has no
    /// photo, the photo is already decoded (it becomes the most recently shown), or is being loaded.
    public func load(_ address: String) async {
        let key = address.lowercased()
        if images[key] != nil { touch(key); return }
        guard let source = sources[key], loading.insert(key).inserted else { return }
        defer { loading.remove(key) }
        let cache = cache
        let decoded = await Task.detached(priority: .utility) { await Self.decode(source, cache: cache) }.value
        // A reload meanwhile may have changed or removed this address's photo.
        guard let decoded, sources[key] == source else { return }
        images[key] = NSImage(cgImage: decoded, size: NSSize(width: decoded.width, height: decoded.height))
        touch(key)
        while recent.count > Self.decodedLimit { images[recent.removeFirst()] = nil }
    }

    private func touch(_ key: String) {
        if let i = recent.lastIndex(of: key) { recent.remove(at: i) }
        recent.append(key)
    }

    private func drop(_ key: String) {
        images[key] = nil
        if let i = recent.lastIndex(of: key) { recent.remove(at: i) }
    }

    /// At launch (final review): delete cached photo files no usable account's contacts reference,
    /// so files of contacts that went while the app was closed do not wait for a reload. Keeps every
    /// URL any row holds, a superset of what the merged book draws. Nothing on a store error.
    public nonisolated static func sweep(store: MailStore, cache: ContactPhotoCache) async {
        let cutoff = Date()
        guard let accounts = try? await store.accounts() else { return }
        let usable = Set(accounts.filter { AccountServices.isUsable(.contacts, account: $0) }.map(\.id))
        guard let rows = try? await store.contacts(accountIds: usable) else { return }
        await cache.prune(keeping: Set(rows.compactMap(\.photoURL)), writtenBefore: cutoff)
    }

    /// What recipient suggestions draw on for one sending account (GRE-381): that account's Google
    /// contacts, when Contacts is usable for it, plus the Mac's when enabled. Never another account's.
    /// Read and merged off the main actor; empty when the store cannot be read. Mac thumbnails are not
    /// read: a suggestion row's photo comes from `images`.
    public func resolvedForSuggestions(accountId: String) async -> [ResolvedContact] {
        let useMac = macEnabled()
        let (store, mac) = (store, mac)
        return await Task.detached(priority: .utility) {
            var google: [ContactRecord] = []
            if let account = try? await store.account(id: accountId),
               AccountServices.isUsable(.contacts, account: account) {
                google = (try? await store.contacts(accountIds: [accountId])) ?? []
            }
            let macContacts = useMac ? await mac.all(withImages: false) : []
            return Array(ContactMerge.merge(mac: macContacts, google: google).values)
        }.value
    }

    private struct Book: Sendable {
        var accounts: Set<String>
        var merged: [String: ResolvedContact]
        var names: [String: String]
        /// Every Google photo URL the book draws: their files stay cached.
        var urls: Set<String>
    }

    private nonisolated static func readBook(store: MailStore, mac: any MacContactsReading,
                                             useMac: Bool) async -> Book? {
        guard let accounts = try? await store.accounts() else { return nil }
        let usable = Set(accounts.filter { AccountServices.isUsable(.contacts, account: $0) }.map(\.id))
        var google: [ContactRecord] = []
        if !usable.isEmpty {
            guard let rows = try? await store.contacts(accountIds: usable) else { return nil }
            google = rows
        }
        let macContacts = useMac ? await mac.all(withImages: true) : []
        let merged = ContactMerge.merge(mac: macContacts, google: google)
        var names: [String: String] = [:]
        var urls = Set<String>()
        for (address, contact) in merged {
            if let name = contact.name { names[address] = name }
            if case .url(let url)? = contact.photo { urls.insert(url) }
        }
        return Book(accounts: usable, merged: merged, names: names, urls: urls)
    }

    private nonisolated static func decode(_ source: ContactPhoto, cache: ContactPhotoCache) async -> CGImage? {
        switch source {
        case .macImage(let data): return thumbnail(data)
        case .url(let url): return await cache.imageData(for: url).flatMap(thumbnail)
        }
    }

    /// Nil when `data` is not an image ImageIO can read.
    nonisolated static func thumbnail(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: photoPixels]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

private struct ContactPhotosKey: EnvironmentKey {
    nonisolated(unsafe) static let defaultValue: ContactPhotos? = nil
}

public extension EnvironmentValues {
    /// Nil until the app target injects one: views then look as they did before contacts existed.
    var contactPhotos: ContactPhotos? {
        get { self[ContactPhotosKey.self] }
        set { self[ContactPhotosKey.self] = newValue }
    }
}
