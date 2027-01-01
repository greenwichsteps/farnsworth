import AppKit
import QuartzCore

/// One open, timed the way a person sees it: from the click or key press that selected the row to the
/// first frame showing the conversation, and to the first frame showing its email drawn.
///
/// `PerfTrace`'s "pane shown" line stops when the reading pane's data is set, before SwiftUI draws it
/// and before the web view lays out the email, so it cannot be compared with a click-to-screen number.
/// This can. Plain arithmetic, no AppKit, so the rules for which mark belongs to which open are tested
/// (`OpenTimelineTests`); `OpenProbe` feeds it from the app.
///
/// All times are seconds on one clock: an `NSEvent.timestamp`, `CACurrentMediaTime()` and a display
/// link's `targetTimestamp` all count from the same boot-time origin.
struct OpenTimeline {
    /// `paint`: the first frame after the reading model committed the conversation, which SwiftUI can
    /// draw while the open is still awaiting its last store reads.
    enum Stage { case paint, conversation, body }

    /// An event older than this did not cause the selection (a programmatic one, a reload).
    static let eventFreshness: Double = 0.5

    struct Result: Equatable {
        let kind: String
        let messages: Int
        let fetched: Int
        let fromEvent: Bool
        /// When the selection reached our code: the gap from the event is input delivery plus whatever
        /// the main thread was still doing.
        let toSelection: Int
        let toData: Int
        let toFirstFrame: Int
        let toBodyLaidOut: Int?
        let toBodyFrame: Int?
        /// The conversation shows no HTML body: its text is native and drew in the first frame.
        var textBody = false
        /// Named marks between the selection and the data, each in ms from the start ("task:45,plan:60").
        var steps = ""
        /// The first frame after the conversation was committed (`Stage.paint`).
        var toPaint: Int? = nil

        /// Kind, counts and milliseconds only, like every `perf` line: never a subject, address or id.
        var line: String {
            func ms(_ v: Int?) -> String { v.map(String.init) ?? "-" }
            return "open-probe kind=\(kind) messages=\(messages) fetched=\(fetched) "
                + "input=\(fromEvent ? "event" : "selection") select=\(toSelection) data=\(toData) frame=\(toFirstFrame) "
                + "body=\(textBody ? "text" : ms(toBodyLaidOut)) bodyframe=\(ms(toBodyFrame))"
                + (toPaint.map { " paint=\($0)" } ?? "")
                + (steps.isEmpty ? "" : " steps=\(steps)")
        }
    }

    private(set) var target: MailTarget?
    private(set) var start: Double = 0
    private(set) var fromEvent = false
    private(set) var selectedAt: Double = 0
    private(set) var dataAt: Double?
    private(set) var firstFrameAt: Double?
    private(set) var bodyAt: Double?
    private(set) var bodyFrameAt: Double?
    private var kind = "none", messages = 0, fetched = 0
    private var webBody = true
    private var steps: [(name: String, at: Double)] = []
    private var paintAt: Double?

    /// A row was selected. Starts over: whatever an earlier open had not finished is dropped. The row
    /// already being timed, handed back again (the List re-reports its selection as rows update), is
    /// not a new open.
    /// Returns the line of the open it replaced, if one was still being timed, so the caller can log it
    /// rather than lose it.
    @discardableResult
    mutating func begin(_ target: MailTarget, event: Double?, now: Double) -> String? {
        if target == self.target { return nil }
        let replaced: String? = self.target == nil ? nil : (makeResult()?.line ?? incompleteLine)
        self = OpenTimeline()
        selectedAt = now
        self.target = target
        if let event, now - event >= 0, now - event < Self.eventFreshness {
            start = event
            fromEvent = true
        } else {
            start = now
        }
        return replaced
    }

    /// The reading pane holds `target`'s conversation. Ignored for any target but the one being timed.
    /// `webBody` false: no HTML body is shown, so the text drew with the conversation itself.
    mutating func shown(_ target: MailTarget, at: Double, kind: String, messages: Int, fetched: Int,
                        webBody: Bool = true) {
        guard target == self.target, dataAt == nil else { return }
        dataAt = at
        self.webBody = webBody
        self.kind = kind
        self.messages = messages
        self.fetched = fetched
    }

    /// A named point on the way from the selection to the data (`OpenProbe.step`), so the line says where
    /// that time went. Only the timed row's, and only before its data is in.
    mutating func step(_ name: String, _ target: MailTarget, at: Double) {
        guard target == self.target, dataAt == nil else { return }
        steps.append((name, at))
    }

    /// An email's web view measured its laid-out height. Counts only once this open's conversation is
    /// in the pane, committed or its data in: before that, the height is the previous conversation's.
    /// (A pooled web view reports nothing while warming: our scripts go in when it is adopted.) A
    /// warmed view can lay the email out before the open's last reads finish, so the commit counts.
    @discardableResult
    mutating func bodyLaidOut(at: Double) -> Bool {
        let committed = dataAt != nil || steps.contains { $0.name == "commit" }
        guard target != nil, committed, bodyAt == nil else { return false }
        bodyAt = at
        return true
    }

    /// The display presented the first frame after `stage`'s mark. The first one counts.
    mutating func framePresented(_ stage: Stage, at: Double) {
        guard target != nil else { return }
        switch stage {
        case .conversation where dataAt != nil && firstFrameAt == nil:
            firstFrameAt = at
            if !webBody { bodyFrameAt = at }
        case .body where bodyAt != nil && bodyFrameAt == nil: bodyFrameAt = at
        case .paint where paintAt == nil && steps.contains(where: { $0.name == "commit" }): paintAt = at
        default: break
        }
    }

    /// The finished open, once both frames are in.
    var result: Result? {
        guard bodyFrameAt != nil else { return nil }
        return makeResult()
    }

    /// Ends an open whose email never drew (no body view, or it took too long), and stops timing.
    mutating func finishWithoutBody() -> Result? {
        defer { self = OpenTimeline() }
        return makeResult()
    }

    /// Which marks an open reached, for one that ended without a result. Counts nothing identifying.
    var incompleteLine: String {
        func yes(_ v: Double?) -> String { v == nil ? "no" : "yes" }
        return "open-probe incomplete kind=\(kind) data=\(yes(dataAt)) frame=\(yes(firstFrameAt)) "
            + "body=\(yes(bodyAt)) bodyframe=\(yes(bodyFrameAt))"
    }

    private func makeResult() -> Result? {
        guard target != nil, let dataAt, let firstFrameAt else { return nil }
        func ms(_ t: Double) -> Int { Int(((t - start) * 1000).rounded()) }
        return Result(kind: kind, messages: messages, fetched: fetched, fromEvent: fromEvent,
                      toSelection: ms(selectedAt), toData: ms(dataAt), toFirstFrame: ms(firstFrameAt),
                      toBodyLaidOut: bodyAt.map(ms), toBodyFrame: bodyFrameAt.map(ms), textBody: !webBody,
                      steps: steps.map { "\($0.name):\(ms($0.at))" }.joined(separator: ","),
                      toPaint: paintAt.map(ms))
    }
}

/// Feeds `OpenTimeline` from the running app and logs each open to the `perf` log (`PerfTrace`).
///
/// OFF unless the app's preferences say otherwise, so it costs nothing in daily use:
///
///     defaults write com.greenwichsteps.farnsworth FarnsworthOpenProbe -bool YES
///
/// It is compiled into release builds on purpose: a Debug build is far slower, so timing one would not
/// say how the app feels. Read the lines back with
///
///     log show --last 30m --style compact --predicate \
///       'subsystem == "com.greenwichsteps.farnsworth" AND category == "perf"' | grep open-probe
///
/// A frame is the display link's `targetTimestamp` at the first callback after the mark: the moment the
/// display shows the frame that callback prepares. The window server can take a frame more, so each
/// number is good to about one frame (8 to 17 ms, by display).
@MainActor
final class OpenProbe: NSObject {
    static let shared = OpenProbe()

    static let defaultsKey = "FarnsworthOpenProbe"
    /// How long to wait for the email to draw before logging the open without it.
    static let bodyTimeout: Duration = .seconds(3)

    let enabled = UserDefaults.standard.bool(forKey: OpenProbe.defaultsKey)
    private var timeline = OpenTimeline()
    private var pending: [(OpenTimeline.Stage, CADisplayLink)] = []
    private var timeout: Task<Void, Never>?

    /// A single row was selected, synchronously with the List's handling of the click or key press, so
    /// the event that caused it is still `NSApp.currentEvent`.
    func selected(_ target: MailTarget) {
        guard enabled, target != timeline.target else { return }
        cancelFrames()
        let event = NSApp.currentEvent.flatMap { e -> Double? in
            switch e.type {
            case .leftMouseDown, .leftMouseUp, .keyDown: e.timestamp
            default: nil
            }
        }
        // An open still waiting (a body not drawn yet when the next row is chosen) is logged as it stands.
        if let replaced = timeline.begin(target, event: event, now: CACurrentMediaTime()) {
            PerfTrace.log.notice("\(replaced, privacy: .public)")
        }
        timeout?.cancel()
        timeout = nil
    }

    /// A named point between the selection and the data (`OpenTimeline.step`). Names only, never data.
    func step(_ name: String, _ target: MailTarget) {
        guard enabled else { return }
        guard target == timeline.target else { return }
        timeline.step(name, target, at: CACurrentMediaTime())
        if name == "commit" { requestFrame(.paint) }
    }

    /// The reading pane holds `target`'s conversation. `webBody`: whether any body it shows is HTML (drawn
    /// by a web view); plain text is native and draws with the conversation.
    func shown(_ target: MailTarget, kind: String, messages: Int, fetched: Int, webBody: Bool) {
        guard enabled else { return }
        guard target == timeline.target, timeline.dataAt == nil else {
            let why = timeline.target == nil ? "no open being timed" : timeline.target == target ? "data already in" : "another row is being timed"
            PerfTrace.log.notice("open-probe skipped kind=\(kind, privacy: .public): \(why, privacy: .public)")
            return
        }
        timeline.shown(target, at: CACurrentMediaTime(), kind: kind, messages: messages, fetched: fetched,
                       webBody: webBody)
        requestFrame(.conversation)
        timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.bodyTimeout)
            guard !Task.isCancelled, let self, self.timeline.target == target else { return }
            self.cancelFrames()
            let incomplete = self.timeline.incompleteLine
            if let r = self.timeline.finishWithoutBody() { PerfTrace.log.notice("\(r.line, privacy: .public)") }
            else { PerfTrace.log.notice("\(incomplete, privacy: .public)") }
        }
    }

    /// An email's web view reported its laid-out height.
    func bodyLaidOut() {
        guard enabled, timeline.bodyLaidOut(at: CACurrentMediaTime()) else { return }
        requestFrame(.body)
    }

    /// Asks for the first frame that can show what the main thread has committed so far. Not straight
    /// away: a display link added now can fire BEFORE this pass of the run loop has laid out and committed
    /// the change (SwiftUI and Core Animation do that in run-loop observers), and its frame would be one
    /// the change cannot make. So the link is added when the run loop is about to sleep, which is after
    /// every commit of the pass; the next frame is the first that can carry it.
    private func requestFrame(_ stage: OpenTimeline.Stage) {
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue,
                                                          false, CFIndex.max) { [weak self, target = timeline.target] _, _ in
            MainActor.assumeIsolated {
                // A newer open started in the same pass: this frame is not its to count.
                guard let self, self.timeline.target == target else { return }
                self.addDisplayLink(stage)
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    private func addDisplayLink(_ stage: OpenTimeline.Stage) {
        // The key or main window, else the visible mailbox window: an app driven in the background has
        // neither, and its window still draws every frame.
        let window = NSApp.keyWindow ?? NSApp.mainWindow
            ?? NSApp.windows.first { $0.isVisible && $0.canBecomeMain }
        guard let view = window?.contentView else { return }
        let link = view.displayLink(target: self, selector: #selector(frame(_:)))
        link.add(to: .main, forMode: .common)
        pending.append((stage, link))
    }

    @objc private func frame(_ link: CADisplayLink) {
        guard let i = pending.firstIndex(where: { $0.1 === link }) else { link.invalidate(); return }
        let stage = pending.remove(at: i).0
        link.invalidate()
        timeline.framePresented(stage, at: link.targetTimestamp)
        if let r = timeline.result {
            timeout?.cancel()
            timeout = nil
            PerfTrace.log.notice("\(r.line, privacy: .public)")
            timeline = OpenTimeline()
        }
    }

    private func cancelFrames() {
        for (_, link) in pending { link.invalidate() }
        pending.removeAll()
    }
}
