import XCTest
@testable import FarnsworthUI
import MailStore

/// `mailto:` links open a New Message (founder, 2026-09-29, parity with other Mac mail apps).
final class MailtoLinkTests: XCTestCase {
    private func link(_ s: String) throws -> MailtoLink { try XCTUnwrap(MailtoLink(try XCTUnwrap(URL(string: s)))) }

    func testTheAddressAndEveryFieldAreRead() throws {
        let l = try link("mailto:ann@x.com?cc=bob@x.com&bcc=cat@x.com&subject=Hello%20there&body=Line%20one%0D%0ALine%20two")
        XCTAssertEqual(l.to, "ann@x.com")
        XCTAssertEqual(l.seed, ComposeSeed(cc: "bob@x.com", bcc: "cat@x.com", subject: "Hello there",
                                           body: "Line one\nLine two"))
    }

    func testSeveralAddressesFromThePathAndFromTo() throws {
        XCTAssertEqual(try link("mailto:a@x.com,b@x.com?to=c@x.com").to, "a@x.com,b@x.com, c@x.com")
    }

    func testHeaderNamesAnyCaseAndAPlusIsAPlus() throws {
        let l = try link("mailto:ann+news@x.com?SUBJECT=1+1")
        XCTAssertEqual(l.to, "ann+news@x.com")
        XCTAssertEqual(l.seed.subject, "1+1", "a plus is literal in mailto, not a space")
    }

    /// A link cannot smuggle a second header line into Subject or To.
    func testALineBreakCannotReachAHeader() throws {
        let l = try link("mailto:ann@x.com%0D%0ABcc:evil@x.com?subject=Hi%0D%0ABcc:%20evil@x.com")
        // By scalar: "\r\n" is ONE Swift Character, so `contains("\n")` would never find it.
        func breaks(_ s: String) -> Bool { s.unicodeScalars.contains { CharacterSet.newlines.contains($0) } }
        XCTAssertFalse(breaks(l.to), l.to.debugDescription)
        XCTAssertFalse(breaks(l.seed.subject), l.seed.subject.debugDescription)
        XCTAssertEqual(l.seed.bcc, "", "a Bcc arrived by way of a line break")
    }

    func testEverythingButTheFiveFieldsIsIgnored() throws {
        let l = try link("mailto:ann@x.com?in-reply-to=%3Cid%40x%3E&attach=/etc/passwd&subject=Hi")
        XCTAssertEqual(l.seed, ComposeSeed(subject: "Hi"))
    }

    func testAnEmptyLinkIsANewMessageWithNothingInIt() throws {
        XCTAssertEqual(try link("mailto:"), MailtoLink(to: ""))
    }

    func testAnythingElseIsNotALink() {
        XCTAssertNil(MailtoLink(URL(string: "https://example.com")!))
        XCTAssertNil(MailtoLink(URL(string: "farnsworth://x")!))
    }
}

@MainActor
final class MailtoInboxTests: XCTestCase {
    func testLinksWaitUntilThereIsAnAccountToSendFrom() {
        let inbox = MailtoInbox()
        XCTAssertTrue(inbox.receive(URL(string: "mailto:a@x.com")!))
        XCTAssertFalse(inbox.receive(URL(string: "https://x.com")!))

        XCTAssertEqual(inbox.takeIntents(sendingFrom: nil), [])
        XCTAssertEqual(inbox.pending.count, 1, "a link that arrived while signed out was dropped")

        XCTAssertEqual(inbox.takeIntents(sendingFrom: "acct"), [.new(to: "a@x.com", accountId: "acct")])
        XCTAssertTrue(inbox.pending.isEmpty)
    }

    func testSeveralLinksOpenInTheOrderTheyArrived() {
        let inbox = MailtoInbox()
        inbox.receive(URL(string: "mailto:first@x.com")!)
        inbox.receive(URL(string: "mailto:second@x.com?subject=2")!)
        XCTAssertEqual(inbox.takeIntents(sendingFrom: "acct"),
                       [.new(to: "first@x.com", accountId: "acct"),
                        .new(to: "second@x.com", accountId: "acct", seed: ComposeSeed(subject: "2"))])
    }

    /// A message a link filled in is where the user starts, not an edit: closing it untouched must not
    /// prompt or autosave a draft nobody wrote (the GRE-469 rule).
    func testALinkedMessageIsFilledInAndNotDirty() async throws {
        let seed = ComposeSeed(cc: "bob@x.com", bcc: "cat@x.com", subject: "Hi", body: "Hello")
        let m = await ComposeModel(intent: .new(to: "ann@x.com", accountId: Account.migratedID, seed: seed),
                                   store: try MailStore(), composing: MultiAccountComposeTests.RecordingComposing())
        XCTAssertEqual([m.to, m.cc, m.bcc, m.subject, m.body.string],
                       ["ann@x.com", "bob@x.com", "cat@x.com", "Hi", "Hello"])
        XCTAssertFalse(m.isDirty)
    }
}

final class DefaultMailAppTests: XCTestCase {
    func testOnlyThisCopyOfTheAppCountsAsTheDefault() throws {
        let here = URL(fileURLWithPath: "/Applications/Farnsworth.app")
        XCTAssertTrue(DefaultMailApp.isDefault(handler: URL(fileURLWithPath: "/Applications/Farnsworth.app/"), app: here))
        XCTAssertFalse(DefaultMailApp.isDefault(handler: URL(fileURLWithPath: "/Users/x/DerivedData/Farnsworth.app"), app: here),
                       "another copy with the same bundle id is not this one")
        XCTAssertFalse(DefaultMailApp.isDefault(handler: URL(fileURLWithPath: "/System/Applications/Mail.app"), app: here))
        XCTAssertFalse(DefaultMailApp.isDefault(handler: nil, app: here))
    }
}

/// Set as Default that did not make this copy the default says why, instead of doing nothing (2026-12-30: on a Mac
/// with two copies the click worked, macOS sent links to the other copy, and the banner stayed with no word).
final class DefaultMailAppNoteTests: XCTestCase {
    private let here = URL(fileURLWithPath: "/Users/x/Downloads/Farnsworth.app")

    func testNoNoteWhenThisCopyIsNowTheDefault() {
        XCTAssertNil(DefaultMailApp.note(succeeded: true, handler: here, handlerIsFarnsworth: true, app: here))
    }

    func testARefusalSaysLinksStillGoWhereTheyWent() {
        XCTAssertEqual(DefaultMailApp.note(succeeded: false, handler: URL(fileURLWithPath: "/System/Applications/Mail.app"),
                                           handlerIsFarnsworth: false, app: here),
                       "Email links still open in your current email app.")
    }

    func testAnotherCopyOfFarnsworthIsNamedByItsFolder() {
        XCTAssertEqual(DefaultMailApp.note(succeeded: true, handler: URL(fileURLWithPath: "/Applications/Farnsworth.app"),
                                           handlerIsFarnsworth: true, app: here),
                       "Email links open another copy of Farnsworth, in Applications.")
    }
}
