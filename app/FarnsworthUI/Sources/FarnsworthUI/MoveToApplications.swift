import AppKit
import os

/// "Move Farnsworth to Applications?" at launch, when the app runs from somewhere it cannot stay: the Downloads
/// folder, its disk image, or the hidden copy macOS runs an app from when it was opened in place after
/// downloading ("translocation"). Sparkle cannot update an app running from a disk image or a translocated copy,
/// and a copy left in Downloads beside one in Applications confuses which one email links open
/// (`DefaultMailApp`). Anywhere else (Applications, ~/Applications, a development build, a folder someone chose)
/// it never asks. The site's disk image already points at Applications; this catches the rest.
public enum MoveToApplications {
    public enum Place: Equatable {
        case downloads, diskImage, translocated

        /// A disk image is read-only and its owner keeps it: copy. From Downloads: move, so no second copy stays.
        var keepsSource: Bool { self == .diskImage }
    }

    static let suppressKey = "moveToApplicationsSuppressed"
    private static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "launch")

    /// Pure: where the app is running from, if that is a place it cannot stay.
    static func place(bundlePath: String, home: String) -> Place? {
        if bundlePath.contains("/AppTranslocation/") { return .translocated }
        if bundlePath.hasPrefix("/Volumes/") { return .diskImage }
        if bundlePath.hasPrefix(home + "/Downloads/") { return .downloads }
        return nil
    }

    static func message(for place: Place) -> String {
        switch place {
        case .downloads, .translocated:
            "Farnsworth is running from your Downloads folder. In Applications it can keep itself up to date."
        case .diskImage:
            "Farnsworth is running from its disk image. In Applications it stays after you eject the image and can keep itself up to date."
        }
    }

    /// An older download, refused over a newer build already in Applications.
    struct NewerInstalled: Error, Equatable {}

    /// Puts the app at `dest`, safely. The source sits in a folder anything the user runs can write to, and the
    /// installed copy loses its quarantine flag and is launched (security reviews, 2026-12-30), so:
    /// 1. refuse a source that is a link, and copy it into `staging` (private, on the destination's volume);
    /// 2. check THAT copy (`validate`: signed by us) and refuse it over a newer build already at `dest` (`build`);
    /// 3. set any app at `dest` aside, move the copy in, and check it again where it landed: on failure take it
    ///    out and put the old one back;
    /// 4. only then send the old one to the Trash (`trash`), and from Downloads the source too (`keepSource`
    ///    keeps a disk image's).
    static func install(from source: URL, to dest: URL, keepSource: Bool, staging: URL,
                        validate: (URL) throws -> Void, build: (URL) -> Int?, trash: (URL) throws -> Void) throws {
        let fm = FileManager.default
        struct Link: Error {}
        guard try source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw Link() }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staged = staging.appendingPathComponent(dest.lastPathComponent)
        let aside = staging.appendingPathComponent("previous", isDirectory: true).appendingPathComponent(dest.lastPathComponent)
        // Gone at the end unless the old copy is still set aside here (its Trash failed): never delete that.
        defer { if !fm.fileExists(atPath: aside.path) { try? fm.removeItem(at: staging) } else { try? fm.removeItem(at: staged) } }
        try fm.copyItem(at: source, to: staged)
        guard try staged.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw Link() }
        try validate(staged)
        let had = fm.fileExists(atPath: dest.path)
        // The installed build counts only if that copy is ours too: a planted "newer" one must not block this.
        if had, (try? validate(dest)) != nil, let old = build(dest), let new = build(staged), old > new { throw NewerInstalled() }
        if had {
            try fm.createDirectory(at: aside.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: dest, to: aside)
        }
        do {
            try fm.moveItem(at: staged, to: dest)
            try validate(dest)
        } catch {
            try? fm.removeItem(at: dest)
            if had { try? fm.moveItem(at: aside, to: dest) }
            throw error
        }
        if had { try trash(aside) }
        if !keepSource { try? trash(source) }
    }

    /// Who may be installed: a Developer ID build of this app by Greenwich Steps LLC. Fixed here rather than read
    /// from the running copy's files, which sit where the source does.
    static let requirementText = #"anchor apple generic and identifier "com.greenwichsteps.farnsworth" and "#
        + #"certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and "#
        + #"certificate leaf[subject.OU] = "T8FBT334MV""#

    /// Whether `app` meets `requirementText`, checked strictly: every architecture, nested code, no symlinks
    /// leaving the bundle.
    static func checkSignedByUs(_ app: URL) throws {
        struct NotOurs: LocalizedError { let status: OSStatus; var errorDescription: String? { "signature check failed (\(status))" } }
        var requirement: SecRequirement?
        var code: SecStaticCode?
        var status = SecRequirementCreateWithString(requirementText as CFString, [], &requirement)
        if status == errSecSuccess { status = SecStaticCodeCreateWithPath(app as CFURL, [], &code) }
        if status == errSecSuccess, let code, let requirement {
            let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate
                                   | kSecCSRestrictSymlinks)
            status = SecStaticCodeCheckValidity(code, flags, requirement)
        }
        guard status == errSecSuccess else { throw NotOurs(status: status) }
    }

    /// CFBundleVersion of the app at `url`, if it has a readable one.
    static func buildNumber(_ url: URL) -> Int? {
        (Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap(Int.init)
    }

    /// Asks once per launch, unless the user chose "Don't ask again". Call after launch, on the main thread.
    @MainActor
    public static func offerIfNeeded(defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: suppressKey),
              let place = place(bundlePath: Bundle.main.bundlePath, home: NSHomeDirectory()) else { return }
        let alert = NSAlert()
        alert.messageText = "Move Farnsworth to Applications?"
        alert.informativeText = message(for: place)
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Not Now")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again"
        let answer = alert.runModal()
        if alert.suppressionButton?.state == .on { defaults.set(true, forKey: suppressKey) }
        guard answer == .alertFirstButtonReturn else { return }
        do {
            try move(from: place)
        } catch {
            log.error("move to Applications failed: \(error.localizedDescription, privacy: .public)")
            let failed = NSAlert()
            if error is NewerInstalled {
                failed.messageText = "A newer Farnsworth is already in Applications"
                failed.informativeText = "Open Farnsworth from the Applications folder instead of this copy."
            } else {
                failed.messageText = "Farnsworth could not be moved"
                failed.informativeText = "Drag Farnsworth into the Applications folder in the Finder, then open it from there."
            }
            failed.runModal()
        }
    }

    @MainActor
    private static func move(from place: Place) throws {
        let running = Bundle.main.bundleURL
        // A translocated app's own path is the hidden copy; the file to move is where it was opened from.
        let source = place == .translocated ? (originalURL(ofTranslocated: running) ?? running) : running
        // Always this name, so "Farnsworth 2.app" from a second download replaces the copy instead of joining it.
        let dest = URL(fileURLWithPath: "/Applications/Farnsworth.app")
        let staging = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                  appropriateFor: dest.deletingLastPathComponent(), create: true)
        try install(from: source, to: dest, keepSource: place.keepsSource, staging: staging,
                    validate: checkSignedByUs, build: buildNumber) { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
        // The user already answered macOS's first-open question for this notarized app, and the copy was just
        // checked, where it now is, to be our Developer ID build. Left in place, the quarantine flag would make macOS run the moved
        // copy translocated too.
        let xattr = Process()
        xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattr.arguments = ["-dr", "com.apple.quarantine", dest.path]
        try? xattr.run()
        xattr.waitUntilExit()
        relaunch(at: dest)
    }

    /// Opens the moved copy once this process has exited (one copy per store, `LaunchGuard`), then quits.
    @MainActor
    private static func relaunch(at app: URL) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "while /bin/kill -0 \(pid) 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$1\"", "sh", app.path]
        try? shell.run()
        NSApp.terminate(nil)
    }

    /// Where a translocated app was opened from, through Security's `SecTranslocateCreateOriginalPathForURL`
    /// (exported but not in the public headers, so looked up at run time; nil if it is ever gone).
    private static func originalURL(ofTranslocated url: URL) -> URL? {
        typealias Fn = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
              let sym = dlsym(handle, "SecTranslocateCreateOriginalPathForURL") else { return nil }
        let fn = unsafeBitCast(sym, to: Fn.self)
        return fn(url as CFURL, nil)?.takeRetainedValue() as URL?
    }
}
