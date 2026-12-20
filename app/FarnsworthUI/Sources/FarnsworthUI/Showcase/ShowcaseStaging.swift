import Foundation

#if DEBUG  // Reached only from the DEBUG showcase launch (final review, 2026-12-18).

/// Staging for the marketing site's Accounts shots (www/site-refresh-design.md, 2026-12-18): the DEBUG
/// showcase launch reads these from `-FarnsworthShowcaseColors` and `-FarnsworthShowcasePause` and applies
/// them through the app's own color and Focus state, so a shot shows exactly what a person would see.
/// Only the sample mailbox's own accounts are ever named; anything else in an argument is dropped.
public enum ShowcaseStaging {
    /// `showcase-personal=blue,showcase-work=orange`: each sample account's color.
    public static func colors(_ argument: String) -> [String: AccountColor] {
        var out: [String: AccountColor] = [:]
        for pair in argument.split(separator: ",") {
            let parts = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, ShowcaseMailbox.accountIDs.contains(parts[0]),
                  let color = AccountColor(rawValue: parts[1]) else { continue }
            out[parts[0]] = color
        }
        return out
    }

    /// `showcase-work`: the sample accounts a Focus has paused, as the Focus filter would record them.
    public static func pause(_ argument: String) -> FocusPause {
        let ids = argument.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { ShowcaseMailbox.accountIDs.contains($0) }
        return FocusPause.none.starting(paused: Set(ids))
    }
}
#endif
