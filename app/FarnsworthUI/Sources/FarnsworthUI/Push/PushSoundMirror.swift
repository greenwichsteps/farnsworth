import Foundation

/// Keeps "New mail sound" in `PushState`, where the notification extension can read it (review
/// 2026-12-18, 5 #3). Written at `start()` and whenever the setting changes; any other default changing
/// costs one read and no keychain write.
@MainActor
public final class PushSoundMirror {
    private let defaults: UserDefaults
    private let state: PushState
    private var written: String?
    private var observer: NSObjectProtocol?

    public init(defaults: UserDefaults = .standard, state: PushState) {
        self.defaults = defaults
        self.state = state
    }

    /// Writes the sound now, then on every change. Calling it twice does nothing.
    public func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.write() }
        }
        write()
    }

    /// A write that fails (a keychain sealed before the first unlock) is tried again at the next change.
    private func write() {
        let value = defaults.string(forKey: NewMailSound.storageKey) ?? NewMailSound.defaultValue
        guard value != written, state.setNewMailSound(value) else { return }
        written = value
    }
}
