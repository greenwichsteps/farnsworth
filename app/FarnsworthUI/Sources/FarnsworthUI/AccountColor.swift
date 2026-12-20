import SwiftUI
import AppKit
import MailStore

/// An account's color (GRE-208): a lettered badge on its list rows in All Accounts, and a dot beside
/// it in the account popup and the compose window's From menu.
///
/// No account has one until the person picks it in Settings > Accounts (founder, 2026-11-26, as
/// another Mac mail app does): with no color, nothing is drawn.
///
/// A fixed palette rather than a color wheel (founder, 2026-11-25), so every choice reads in both
/// themes: each value clears `LabelColor.minimumRatio` on the list and sidebar grounds of its theme,
/// which `AccountColorsTests` walks. The hues follow the macOS system colors; the light values are
/// darkened where the system's own fail 3:1 on white (orange, green, teal, brown). No red, which
/// this app uses for Draft and for errors, and no yellow, which cannot clear 3:1 on white and
/// stay yellow.
///
/// Client-local presentation (A-001): Gmail has no account color to keep in step with.
public enum AccountColor: String, CaseIterable, Identifiable, Sendable {
    case blue, orange, green, purple, pink, teal, brown, graphite

    public var id: String { rawValue }

    /// The name a swatch is announced and helped by.
    public var title: String { rawValue.capitalized }

    public func value(dark: Bool) -> DSColor {
        switch self {
        case .blue:     dark ? .hex("#0A84FF") : .hex("#007AFF")
        case .orange:   dark ? .hex("#FF9F0A") : .hex("#E8590C")
        case .green:    dark ? .hex("#30D158") : .hex("#2B9A47")
        case .purple:   dark ? .hex("#BF5AF2") : .hex("#A550D6")
        case .pink:     dark ? .hex("#FF375F") : .hex("#E0306A")
        case .teal:     dark ? .hex("#40C8E0") : .hex("#1A8FA3")
        case .brown:    dark ? .hex("#AC8E68") : .hex("#A2845E")
        case .graphite: dark ? .hex("#98989D") : .hex("#7A7A80")
        }
    }

    public func color(dark: Bool) -> Color { value(dark: dark).color }

    /// The list badge's fill (founder, 2026-11-25, approximating another Mac mail app): the LIGHT value in both
    /// themes, because the badge carries a white letter and the dark values are too bright for one
    /// (dark orange, green and teal are about 2:1 against white). The light values clear
    /// `badgeTextRatio` against white and `LabelColor.minimumRatio` against both list grounds.
    public var badgeFill: DSColor { value(dark: false) }

    /// The floor for the badge's white letter on its fill. 3:1, not text's 4.5:1: the letter is a
    /// one-glyph identifier the fill already carries (another Mac mail app's own badges sit lower), and 4.5:1
    /// would push half the palette toward the same dark muddy tones.
    public static let badgeTextRatio: Double = 3

    /// Follows the appearance of whatever draws it, for AppKit-drawn places (a menu item's image) that
    /// do not re-render with SwiftUI's color scheme.
    public var nsColor: NSColor {
        NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let c = value(dark: dark)
            return NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a)
        }
    }
}

/// Where each account's color is kept: UserDefaults in the app, memory in tests. The same shape as
/// `NotificationDefaults`, for the same reason.
public struct AccountColorDefaults: Sendable {
    let read: @Sendable (String) -> String?
    /// Nil removes the account's color.
    let write: @Sendable (String, String?) -> Void

    public init(read: @escaping @Sendable (String) -> String?, write: @escaping @Sendable (String, String?) -> Void) {
        self.read = read; self.write = write
    }

    static func key(_ accountId: String) -> String { "accountColor.\(accountId)" }

    public static let standard = AccountColorDefaults(
        read: { UserDefaults.standard.string(forKey: key($0)) },
        write: { id, value in
            if let value { UserDefaults.standard.set(value, forKey: key(id)) }
            else { UserDefaults.standard.removeObject(forKey: key(id)) }
        })

    /// In-memory, for tests.
    public static func transient() -> AccountColorDefaults {
        let box = Box()
        return AccountColorDefaults(read: { box[$0] }, write: { box[$0] = $1 })
    }

    /// Nil for an account with no color, and for a value this build does not know.
    func color(for accountId: String) -> AccountColor? {
        read(accountId).flatMap(AccountColor.init(rawValue:))
    }

    func set(_ color: AccountColor?, for accountId: String) { write(accountId, color?.rawValue) }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String: String] = [:]
        subscript(key: String) -> String? {
            get { lock.lock(); defer { lock.unlock() }; return stored[key] }
            set { lock.lock(); defer { lock.unlock() }; stored[key] = newValue }
        }
    }
}

/// What a list row draws at the end of its first line in All Accounts (GRE-208), for an account with
/// a color: the color and one letter.
public struct AccountBadge: Equatable, Sendable {
    public let color: AccountColor
    public let letter: String

    public init(color: AccountColor, letter: String) { self.color = color; self.letter = letter }

    /// The nickname's first letter when one is set; otherwise the address's domain's (gmail.com is
    /// G); for an address with no domain, its own first letter. Uppercased; "?" for nothing at all.
    public static func letter(nickname: String?, address: String) -> String {
        func first(_ s: Substring) -> String? {
            s.first(where: { !$0.isWhitespace }).map { String($0).uppercased() }
        }
        if let nickname, let l = first(Substring(nickname)) { return l }
        if let at = address.lastIndex(of: "@"), let l = first(address[address.index(after: at)...]) { return l }
        return first(Substring(address)) ?? "?"
    }
}

/// The one owner of every account's color (GRE-208), shared by the mailbox window, the compose
/// windows and Settings, so a change in Settings reaches the list's rows with no reload.
///
/// `colors` is computed once per account-list change or color change, never per row: a row's bar is
/// one dictionary lookup (CLAUDE.md, "nothing per row may scan the list").
@MainActor
@Observable
public final class AccountColors {
    /// The app's instance. Tests build their own over `.transient()`.
    public static let shared = AccountColors(defaults: .standard)

    /// The color of every known account that has one, keyed by account id.
    public private(set) var colors: [String: AccountColor] = [:]
    /// The list badge of every known account with a color, keyed by account id: built with `colors`,
    /// so a row's badge is one lookup.
    public private(set) var badges: [String: AccountBadge] = [:]
    /// Each known account's badge letter, from the last account list, so `set` can rebuild one badge.
    private var letters: [String: String] = [:]
    private let defaults: AccountColorDefaults

    public init(defaults: AccountColorDefaults) { self.defaults = defaults }

    /// The account list changed (or was first read): reads each account's stored color.
    public func update(accounts: [Account]) {
        var map: [String: AccountColor] = [:]
        for account in accounts { if let c = defaults.color(for: account.id) { map[account.id] = c } }
        if map != colors { colors = map }
        letters = Dictionary(accounts.map {
            ($0.id, AccountBadge.letter(nickname: $0.nickname, address: $0.email ?? $0.id))
        }, uniquingKeysWith: { first, _ in first })
        let built = map.reduce(into: [String: AccountBadge]()) { out, entry in
            out[entry.key] = AccountBadge(color: entry.value, letter: letters[entry.key] ?? "?")
        }
        if built != badges { badges = built }
    }

    /// The person picked a color in Settings > Accounts, or None (nil).
    public func set(_ color: AccountColor?, for accountId: String) {
        defaults.set(color, for: accountId)
        colors[accountId] = color
        if let color, let letter = letters[accountId] {
            badges[accountId] = AccountBadge(color: color, letter: letter)
        } else {
            badges[accountId] = nil
        }
    }
}

private struct AccountColorsKey: EnvironmentKey {
    static let defaultValue: AccountColors? = nil
}

public extension EnvironmentValues {
    /// For views outside the mailbox window's coordinator: the compose window's From menu and
    /// Settings > Accounts. Nil draws no account colors at all.
    var accountColors: AccountColors? {
        get { self[AccountColorsKey.self] }
        set { self[AccountColorsKey.self] = newValue }
    }
}

/// A colored dot as an `NSImage`, for menu items: AppKit menus draw an item's image (when they draw
/// one at all) from the NSImage, not from SwiftUI shapes. Not a template, so the menu keeps its color;
/// drawn through `nsColor`, so it follows the menu's own appearance.
public enum AccountColorDot {
    public static let diameter: CGFloat = 8

    @MainActor private static var cache: [AccountColor: NSImage] = [:]

    @MainActor
    public static func image(_ color: AccountColor) -> NSImage {
        if let hit = cache[color] { return hit }
        let size = NSSize(width: diameter, height: diameter)
        let image = NSImage(size: size, flipped: false) { rect in
            color.nsColor.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = color.title
        cache[color] = image
        return image
    }
}

/// An account's menu item: its title, and its color dot as the item's image (GRE-208).
///
/// `.labelStyle(.titleAndIcon)` is the point (GRE-742). macOS 27 hides menu item images unless the item
/// asks for them (the rule GRE-471 met in the Go menu), so without it the account picker and the From
/// menu drew titles only. A symbol, when given, wins over the dot (the From menu's checkmark); with
/// neither, the item has no image.
public struct AccountMenuLabel: View {
    let title: String
    let color: AccountColor?
    let systemImage: String?

    public init(_ title: String, color: AccountColor?, systemImage: String? = nil) {
        self.title = title
        self.color = color
        self.systemImage = systemImage
    }

    public var body: some View {
        Label {
            Text(title)
        } icon: {
            if let systemImage {
                Image(systemName: systemImage)
            } else if let color {
                Image(nsImage: AccountColorDot.image(color))
            }
        }
        .labelStyle(.titleAndIcon)
    }
}
