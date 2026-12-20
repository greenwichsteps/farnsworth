import Foundation

/// How long a send is held before it actually goes, so it can be taken back (GRE-200).
///
/// The delay is real: the message is a Gmail draft the whole time, and nothing leaves until the hold
/// expires. That is why Undo can be honest rather than a recall that races delivery.
///
/// Five seconds by default, which is Gmail's own default. Off is offered because the delay is a real
/// cost on every send and some people would rather not pay it.
public enum UndoSendDelay {
    public static let storageKey = "undoSendDelay"
    public static let defaultSeconds: Double = 5

    /// The options, in seconds. Gmail offers 5/10/20/30; zero is our "off".
    public static let options: [Double] = [0, 5, 10, 20, 30]

    /// The setting as `@AppStorage(storageKey)` holds it in `defaults`: the default when never set,
    /// and 0 (Off) when Off was chosen.
    public static func stored(in defaults: UserDefaults) -> Double {
        defaults.object(forKey: storageKey) == nil ? defaultSeconds : defaults.double(forKey: storageKey)
    }

    public static func title(_ seconds: Double) -> String {
        seconds == 0 ? "Off" : "\(Int(seconds)) seconds"
    }
}
