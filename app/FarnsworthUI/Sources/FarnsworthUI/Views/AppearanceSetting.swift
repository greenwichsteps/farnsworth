import SwiftUI
import AppKit

/// Light / Dark / System, independent of the rest of the OS.
///
/// A first slice of GRE-184's theming, added because dark mode was otherwise unverifiable without
/// switching the whole machine — which is a poor thing to ask of anyone mid-session, and a poor thing
/// to ask of a user who simply wants one dark app.
///
/// It works by setting `NSApp.appearance`, which AppKit propagates into SwiftUI's `colorScheme`, so
/// the existing `palette` mapping needs no change: pick the appearance and the design tokens follow.
public enum AppearanceSetting: String, CaseIterable, Identifiable, Sendable {
    case system, light, dark

    /// The `@AppStorage` key, shared by View > Appearance, the launch applier and Settings (GRE-448), so
    /// the three cannot drift onto different keys.
    public static let storageKey = "appearance"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: return "Match System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    /// `nil` hands control back to the system, which is what `NSApp.appearance = nil` means.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    /// `@MainActor` because it mutates AppKit. Both current callers are already on the main actor, so
    /// this is latent rather than live — but `apply()` is public on a public enum, so without the
    /// annotation the next caller off the main thread compiles with only a warning. It was in fact the
    /// package's only warning. Annotated, that becomes a compile error instead.
    @MainActor
    public func apply() { NSApplication.shared.appearance = nsAppearance }
}

/// The View > Appearance menu. Separate from the setting so the app target can place it among its
/// other commands without `FarnsworthUI` knowing anything about the scene.
public struct AppearanceCommands: View {
    @AppStorage(AppearanceSetting.storageKey) private var appearance = AppearanceSetting.system

    public init() {}

    public var body: some View {
        ForEach(AppearanceSetting.allCases) { option in
            Button {
                appearance = option
                option.apply()
            } label: {
                // A checkmark rather than a Picker: a Picker inside a CommandGroup renders as a
                // submenu with its own label, which is one level deeper than the menu wants to be.
                Text(option == appearance ? "✓ \(option.title)" : "   \(option.title)")
            }
        }
    }
}

/// Applies the stored appearance at launch, so the choice survives a relaunch.
public struct AppearanceApplier: ViewModifier {
    @AppStorage(AppearanceSetting.storageKey) private var appearance = AppearanceSetting.system

    public func body(content: Content) -> some View {
        content.task(id: appearance) { appearance.apply() }
    }
}

extension View {
    public func appliesStoredAppearance() -> some View { modifier(AppearanceApplier()) }
}
