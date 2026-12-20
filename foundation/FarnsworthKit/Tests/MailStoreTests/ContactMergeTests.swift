import XCTest
@testable import MailStore

final class ContactMergeTests: XCTestCase {
    private func rec(_ source: String, _ rn: String, _ addr: String, name: String? = nil,
                     photo: String? = nil) -> ContactRecord {
        ContactRecord(accountId: "a", source: source, resourceName: rn, address: addr,
                      name: name, photoURL: photo)
    }

    func testMacWinsNameAndPhoto() {
        let mac = [MacContact(name: "Mac Ann", emails: ["ann@x.com"], imageData: Data([1]))]
        let g = [rec("contacts", "people/1", "ann@x.com", name: "G Ann", photo: "https://p/1")]
        let r = ContactMerge.merge(mac: mac, google: g)["ann@x.com"]
        XCTAssertEqual(r?.name, "Mac Ann")
        XCTAssertEqual(r?.photo, .macImage(Data([1])))
    }

    func testMacWithoutPhotoFallsThroughToGooglePhoto() {
        let mac = [MacContact(name: "Mac Ann", emails: ["ann@x.com"], imageData: nil)]
        let g = [rec("contacts", "people/1", "ann@x.com", name: "G Ann", photo: "https://p/1")]
        let r = ContactMerge.merge(mac: mac, google: g)["ann@x.com"]
        XCTAssertEqual(r?.name, "Mac Ann")
        XCTAssertEqual(r?.photo, .url("https://p/1"))
    }

    func testSourceOrderContactsDirectoryOther() {
        let g = [
            rec("otherContacts", "o/1", "a@x.com", name: "Other", photo: "https://o"),
            rec("directory", "d/1", "a@x.com", name: "Dir", photo: "https://d"),
        ]
        var r = ContactMerge.merge(mac: [], google: g)["a@x.com"]
        XCTAssertEqual(r?.name, "Dir")
        XCTAssertEqual(r?.photo, .url("https://d"))
        r = ContactMerge.merge(mac: [], google: g + [rec("contacts", "p/1", "a@x.com", name: "Mine")])["a@x.com"]
        XCTAssertEqual(r?.name, "Mine")
        XCTAssertEqual(r?.photo, .url("https://d"))
    }

    func testTwoEmailsYieldTwoEntries() {
        let mac = [MacContact(name: "Bo", emails: ["b1@x.com", "b2@x.com"], imageData: nil)]
        let m = ContactMerge.merge(mac: mac, google: [])
        XCTAssertEqual(Set(m.keys), ["b1@x.com", "b2@x.com"])
        XCTAssertEqual(m["b2@x.com"]?.name, "Bo")
    }

    func testAddressesLowercasedTrimmedEmptySkipped() {
        let mac = [MacContact(name: "Cy", emails: ["  Cy@X.COM ", "  "], imageData: nil)]
        let m = ContactMerge.merge(mac: mac, google: [rec("contacts", "p/1", " Cy@x.com", name: "G")])
        XCTAssertEqual(Set(m.keys), ["cy@x.com"])
        XCTAssertEqual(m["cy@x.com"]?.address, "cy@x.com")
        XCTAssertEqual(m["cy@x.com"]?.name, "Cy")
    }

    func testEmptyNameCountsAsNone() {
        let mac = [MacContact(name: "   ", emails: ["d@x.com"], imageData: nil)]
        let g = [rec("contacts", "p/1", "d@x.com", name: ""), rec("directory", "d/1", "d@x.com", name: "Dee")]
        XCTAssertEqual(ContactMerge.merge(mac: mac, google: g)["d@x.com"]?.name, "Dee")
    }

    func testSameSourceDisagreementPicksSmallerResourceName() {
        let a = rec("contacts", "people/2", "e@x.com", name: "Two", photo: "https://2")
        let b = rec("contacts", "people/1", "e@x.com", name: "One", photo: "https://1")
        for order in [[a, b], [b, a]] {
            let r = ContactMerge.merge(mac: [], google: order)["e@x.com"]
            XCTAssertEqual(r?.name, "One")
            XCTAssertEqual(r?.photo, .url("https://1"))
        }
    }

    func testSameSourcePrefersARowThatHasTheFieldOverSmallerEmptyOne() {
        let a = rec("contacts", "people/1", "f@x.com", name: nil, photo: nil)
        let b = rec("contacts", "people/2", "f@x.com", name: "Eff", photo: "https://2")
        let r = ContactMerge.merge(mac: [], google: [a, b])["f@x.com"]
        XCTAssertEqual(r?.name, "Eff")
        XCTAssertEqual(r?.photo, .url("https://2"))
    }

    func testFirstMacContactWinsOnDisagreement() {
        let mac = [MacContact(name: "First", emails: ["g@x.com"], imageData: nil),
                   MacContact(name: "Second", emails: ["g@x.com"], imageData: nil)]
        XCTAssertEqual(ContactMerge.merge(mac: mac, google: [])["g@x.com"]?.name, "First")
    }

    func testAddressWithNoNameOrPhotoStillResolves() {
        let m = ContactMerge.merge(mac: [], google: [rec("otherContacts", "o/1", "h@x.com")])
        XCTAssertEqual(m["h@x.com"], ResolvedContact(address: "h@x.com", name: nil, photo: nil))
    }
}
