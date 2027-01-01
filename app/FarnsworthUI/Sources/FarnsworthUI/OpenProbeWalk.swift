import AppKit

/// Walks the conversation list by itself so `OpenProbe` can time opens on a Mac nobody is at: Down
/// arrow `steps` times, then Up arrow as many (the way back opens rows whose mail the way down stored).
///
/// OFF unless asked for, on top of the probe itself:
///
///     defaults write com.greenwichsteps.farnsworth FarnsworthOpenProbe -bool YES
///     defaults write com.greenwichsteps.farnsworth FarnsworthOpenProbeWalk -int 30
///
/// The keys are posted into the app's own event queue (`NSApp.postEvent`), so they reach the list
/// through `NSApplication.sendEvent` like a key press from the keyboard and are `NSApp.currentEvent`
/// when the selection changes, which is what lets the probe time each open from its key. Posting to our
/// own queue needs no Accessibility permission (macOS 27 offers no way to grant one over ssh). What it
/// leaves out is the trip from the keyboard through the window server, the same for every build.
/// Logs `open-probe walk done` (or why it could not start), counts only, when it ends.
@MainActor
enum OpenProbeWalk {
    static let defaultsKey = "FarnsworthOpenProbeWalk"
    static let maxSteps = 200
    /// Time for the first sync and the window to settle before the first key.
    static let startDelay: Duration = .seconds(15)
    static let interval: Duration = .milliseconds(1500)

    /// Steps to walk, or nil when the walk is off.
    static func steps(probe: Bool, walk: Int) -> Int? {
        guard probe, walk > 0 else { return nil }
        return min(walk, maxSteps)
    }

    static func keys(steps: Int) -> [UInt16] {
        Array(repeating: 125, count: steps) + Array(repeating: 126, count: steps)
    }

    struct Candidate: Equatable {
        let isSourceList: Bool
        let minX: CGFloat
        let width: CGFloat
    }

    /// The conversation list among the window's tables: not the sidebar (a source list), the leftmost
    /// of the rest.
    static func pick(_ candidates: [Candidate]) -> Int? {
        candidates.indices
            .filter { !candidates[$0].isSourceList && candidates[$0].width > 0 }
            .min { candidates[$0].minX < candidates[$1].minX }
    }

    static func keyEvent(code: UInt16, down: Bool, windowNumber: Int) -> NSEvent? {
        let scalar = code == 125 ? NSDownArrowFunctionKey : NSUpArrowFunctionKey
        let chars = String(UnicodeScalar(scalar)!)
        return NSEvent.keyEvent(with: down ? .keyDown : .keyUp, location: .zero,
                                modifierFlags: [.numericPad, .function],
                                timestamp: ProcessInfo.processInfo.systemUptime,
                                windowNumber: windowNumber, context: nil, characters: chars,
                                charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)
    }

    private static var started = false

    /// Starts the walk once per launch when the preferences ask for it.
    static func startIfAsked() {
        guard !started, let steps = steps(probe: OpenProbe.shared.enabled,
                                          walk: UserDefaults.standard.integer(forKey: defaultsKey)) else { return }
        started = true
        Task { @MainActor in
            try? await Task.sleep(for: startDelay)
            let windows = NSApp.windows.filter { $0.isVisible && $0.canBecomeMain }
            guard let (window, table) = windows.lazy.compactMap({ w in listTable(in: w).map { (w, $0) } }).first else {
                // Counts and kinds only, to say why.
                let seen = windows.map { w -> String in
                    var t: [String] = []
                    func collect(_ v: NSView) {
                        if let x = v as? NSTableView { t.append("\(x is NSOutlineView ? "o" : "t")\(x.style.rawValue)/\(x.selectionHighlightStyle.rawValue)@\(Int(x.convert(x.bounds, to: nil).minX))") }
                        v.subviews.forEach(collect)
                    }
                    w.contentView.map(collect)
                    return t.joined(separator: ",")
                }
                PerfTrace.log.notice("open-probe walk not started: no conversation list windows=\(NSApp.windows.count, privacy: .public) visible=\(windows.count, privacy: .public) tables=\(seen.joined(separator: "|"), privacy: .public)")
                return
            }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(table)
            for code in keys(steps: steps) {
                for down in [true, false] {
                    if let e = keyEvent(code: code, down: down, windowNumber: window.windowNumber) {
                        NSApp.postEvent(e, atStart: false)
                    }
                }
                try? await Task.sleep(for: interval)
            }
            PerfTrace.log.notice("open-probe walk done keys=\(steps * 2, privacy: .public)")
        }
    }

    private static func listTable(in window: NSWindow) -> NSTableView? {
        guard let root = window.contentView else { return nil }
        var tables: [NSTableView] = []
        func collect(_ v: NSView) {
            if let t = v as? NSTableView { tables.append(t) }
            v.subviews.forEach(collect)
        }
        collect(root)
        let candidates = tables.map { t in
            let frame = (t.enclosingScrollView ?? t).convert((t.enclosingScrollView ?? t).bounds, to: nil)
            // SwiftUI builds a selectable List on an outline view too, so the class says nothing; the
            // sidebar is the one in the source-list style.
            return Candidate(isSourceList: t.style == .sourceList,
                             minX: frame.minX, width: frame.width)
        }
        return pick(candidates).map { tables[$0] }
    }
}
