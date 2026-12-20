import Foundation

/// Whether the app is frontmost, running-but-not-frontmost, or the display/system is asleep.
public enum AppActivity: Equatable, Sendable { case active, inactive, asleep }

/// Pure policy: how long to wait before the next background sync, per activity. `nil` = paused.
public enum SyncSchedulePolicy {
    public static func interval(for a: AppActivity) -> Duration? {
        switch a {
        case .active:   return .seconds(15)   // near-real-time while the user is looking
        case .inactive: return .seconds(60)   // unchanged from the old fixed cadence
        case .asleep:   return nil            // paused: no polling; `SyncScheduler` syncs at once on wake
        }
    }
}
