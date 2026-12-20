import XCTest
@testable import FarnsworthUI
import MailStore

/// When the GRE-188 bar shows, and whether it offers Always (§7.1, §7.2).
@MainActor
final class RemoteImagesBarTests: XCTestCase {
    private func message(policy: ImagePolicy, remote: Bool, spam: Bool = false,
                         address: String = "a@x.com") -> ReadingMessage {
        ReadingMessage(id: "m1", accountId: Account.migratedID, sender: "A", senderAddress: address,
                       senderAddressDisplay: address,
                       date: "", dateCompact: "", snippet: "", isUnread: false,
                       isStarred: false, isSent: false, isDraft: false, isInTrash: false,
                       to: [], cc: [], bcc: [],
                       body: .html("<p>hi</p>"), attachments: [],
                       isInSpam: spam, hasRemoteImages: remote, imagePolicy: policy)
    }

    func testTheBarShowsOnlyWhileRemoteReferencesAreBlocked() {
        XCTAssertTrue(RemoteImagesBar.isShown(for: message(policy: .embeddedOnly, remote: true)))
        XCTAssertFalse(RemoteImagesBar.isShown(for: message(policy: .remoteAllowed, remote: true)), "already loaded")
        XCTAssertFalse(RemoteImagesBar.isShown(for: message(policy: .embeddedOnly, remote: false)),
                       "a plain email with no remote images shows no bar")
    }

    /// Founder, 2026-11-28: the blocked bar is one short line with only Load images; Always comes after.
    func testTheCaptionsAreShort() {
        XCTAssertEqual(RemoteImagesBar.caption(.blocked), "Remote images hidden.")
        XCTAssertEqual(RemoteImagesBar.caption(.offerAlways(senderAddress: "a@x.com")), "Images loaded.")
        XCTAssertEqual(RemoteImagesBar.alwaysTitle, "Always load from this sender")
    }

    /// Security review L2: a message Gmail could not tie to its From domain says so, since that is why
    /// a trusted sender's images stayed hidden. One not yet checked (nil) reads as before.
    func testAnUnconfirmedSenderSaysWhyImagesAreHidden() {
        XCTAssertEqual(RemoteImagesBar.caption(.unconfirmed), "Remote images hidden. Gmail could not verify the sender.")
        var m = message(policy: .embeddedOnly, remote: true)
        XCTAssertEqual(RemoteImagesBar.blockedStep(for: m), .blocked)
        m.senderAuthenticated = true
        XCTAssertEqual(RemoteImagesBar.blockedStep(for: m), .blocked)
        m.senderAuthenticated = false
        XCTAssertEqual(RemoteImagesBar.blockedStep(for: m), .unconfirmed)
    }
}
