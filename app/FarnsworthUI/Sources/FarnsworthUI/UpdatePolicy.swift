/// Whether this build checks our update feed (Sparkle, `app/Farnsworth/Updates.swift`).
///
/// Only a Release build signed by our own Apple team does. Our feed offers only builds we signed, so a copy
/// someone built themselves (`app/BUILDING.md`: signed for one Mac only, or by their own team) would be
/// offered our paid edition over theirs, or fail Sparkle's signature comparison every day. Debug builds
/// never check either: a development build would "update" itself to whatever was last published.
public enum UpdatePolicy {
    /// Greenwich Steps LLC, the team that signs every build in our feed (`scripts/release.sh`).
    public static let releaseTeamID = "T8FBT334MV"

    /// `signingTeamID` is the running app's own signing team, nil when it has none.
    public static func isEnabled(isDebugBuild: Bool, signingTeamID: String?) -> Bool {
        !isDebugBuild && signingTeamID == releaseTeamID
    }
}
