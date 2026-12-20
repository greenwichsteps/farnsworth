import Foundation

/// Our Google OAuth client, read at run time so the source holds no value and builds as it is.
///
/// The app and its notification extension read their Info.plist (`FarnsworthGoogleClientID`,
/// `FarnsworthGoogleClientSecret`), which Xcode fills from the gitignored `app/Config/Secrets.xcconfig`
/// (`Secrets.xcconfig.example` says how). The live command-line harness reads the environment
/// (`FARNSWORTH_GOOGLE_CLIENT_ID`, `FARNSWORTH_GOOGLE_CLIENT_SECRET`). With neither, both are empty: a
/// build from the public source, which has no client of ours, so every account signs in through its
/// owner's personal Google Cloud project (`OAuthClient.hasBuiltIn`, `app/own-client-design.md`).
///
/// Google says a desktop client's secret "is obviously not treated as a secret"; it is kept out of the
/// source anyway, because the public repository must not sign anyone in through our client.
enum Secrets {
    static let clientID = value(plist: "FarnsworthGoogleClientID", environment: "FARNSWORTH_GOOGLE_CLIENT_ID")
    static let clientSecret = value(plist: "FarnsworthGoogleClientSecret", environment: "FARNSWORTH_GOOGLE_CLIENT_SECRET")

    static func value(plist key: String, environment name: String,
                      info: [String: Any]? = Bundle.main.infoDictionary,
                      env: [String: String] = ProcessInfo.processInfo.environment) -> String {
        // An unset build setting expands to "" in the plist; an unexpanded one would read "$(...)".
        if let v = info?[key] as? String, !v.isEmpty, !v.hasPrefix("$(") { return v }
        return env[name] ?? ""
    }
}
