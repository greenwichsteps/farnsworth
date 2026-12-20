import Combine
import SwiftUI
import Sparkle
import FarnsworthUI
import FarnsworthScripting

/// App updates through Sparkle 2 (founder, 2026-09-29), for the closed program: without it every fix
/// would mean asking each tester to download a zip and replace the app by hand.
///
/// The feed, its public signing key and the schedule are in Info.plist (`SUFeedURL`,
/// `SUPublicEDKey`, `SUEnableAutomaticChecks`, `SUScheduledCheckInterval`): a daily check that ASKS
/// before installing (`SUAutomaticallyUpdate` false), so an update never lands mid-email unannounced.
/// Sparkle verifies each download against the EdDSA public key AND requires the new app to carry the
/// same Developer ID signature as the one running.
///
/// **Off in Debug builds, and in any build not signed by our team** (`UpdatePolicy`). A development
/// build checking the release feed would offer to "update" itself to whatever was last published,
/// replacing the build being worked on; a copy someone built themselves (`app/BUILDING.md`) would be
/// offered our build over theirs.
@MainActor
enum Updates {
    static let isEnabled: Bool = {
        #if DEBUG
        let isDebugBuild = true
        #else
        let isDebugBuild = false
        #endif
        return UpdatePolicy.isEnabled(isDebugBuild: isDebugBuild, signingTeamID: CommandLineTool.ownTeamID())
    }()

    /// One controller for the app's lifetime. `startingUpdater` is what schedules the daily check.
    static let controller = SPUStandardUpdaterController(startingUpdater: isEnabled,
                                                         updaterDelegate: nil,
                                                         userDriverDelegate: nil)
}

/// "Check for Updates…" in the app menu, enabled only while Sparkle can check (not mid-check, and
/// never in a Debug build, whose updater is not started).
struct CheckForUpdatesCommand: View {
    @ObservedObject private var model = CheckForUpdatesModel(updater: Updates.controller.updater)

    var body: some View {
        Button("Check for Updates…") { Updates.controller.updater.checkForUpdates() }
            .disabled(!model.canCheckForUpdates)
    }
}

@MainActor
final class CheckForUpdatesModel: ObservableObject {
    @Published private(set) var canCheckForUpdates = false

    init(updater: SPUUpdater) {
        guard Updates.isEnabled else { return }
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
    }
}
