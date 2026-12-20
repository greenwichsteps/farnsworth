import SwiftUI

/// How a compose closes itself, now that it is a real window rather than a sheet.
///
/// `@Environment(\.dismiss)` reaches sheets, popovers and windows opened with `openWindow`. It does
/// NOT reach an `NSWindow` built by hand around an `NSHostingController`, and it does not complain:
/// Send would queue the message and leave the window sitting there. `ComposeWindowPresenter` sets
/// this to close its own window, and the default is a no-op so a preview or a test can host the view
/// without one.
public struct CloseComposeAction: @unchecked Sendable {
    let run: @MainActor (_ force: Bool) -> Void
    public init(run: @escaping @MainActor (_ force: Bool) -> Void) { self.run = run }

    /// Close without asking. For the paths where there is nothing left to ask about: the message has
    /// been queued, or the draft has just been saved, or the user has just said discard.
    @MainActor public func callAsFunction() { run(true) }

    /// Ask first, if there is anything to lose. Routed through the window's own close so that Escape,
    /// Cancel, ⌘W and the red button all raise the SAME prompt — one question with two answer
    /// surfaces is how they drift apart.
    @MainActor public func requestingConfirmation() { run(false) }
}

private struct CloseComposeKey: EnvironmentKey {
    // `@unchecked` on the action above, and `nonisolated(unsafe)` here, for the same reason:
    // the closure is only ever created and run on the main actor, and Swift cannot see that
    // through an `EnvironmentKey`'s static requirement.
    nonisolated(unsafe) static let defaultValue = CloseComposeAction { _ in }
}

extension EnvironmentValues {
    public var closeCompose: CloseComposeAction {
        get { self[CloseComposeKey.self] }
        set { self[CloseComposeKey.self] = newValue }
    }
}

/// How a compose window names the draft it holds to `ComposeWindowPresenter`, so opening that draft
/// again brings this window forward (founder, 2026-11-04). Same main-actor reasoning as above.
public struct NameComposeDraftAction: @unchecked Sendable {
    let name: @MainActor (String?) -> Void
    @MainActor public func callAsFunction(_ draft: String?) { name(draft) }
}

private struct NameComposeDraftKey: EnvironmentKey {
    nonisolated(unsafe) static let defaultValue = NameComposeDraftAction { _ in }
}

extension EnvironmentValues {
    public var nameComposeDraft: NameComposeDraftAction {
        get { self[NameComposeDraftKey.self] }
        set { self[NameComposeDraftKey.self] = newValue }
    }
}
