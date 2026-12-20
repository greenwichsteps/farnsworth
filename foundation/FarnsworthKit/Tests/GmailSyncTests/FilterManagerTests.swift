import XCTest
import GmailAPI
@testable import GmailSync

final class FilterManagerTests: XCTestCase {
    func testListMapsWireToDomain() async throws {
        let fake = FakeGmailAPI()
        fake.filters = [GmailFilter(id: "Filter_9",
                                    criteria: .init(from: "a@b.com", hasAttachment: true),
                                    action: .init(addLabelIds: ["L1"]))]
        let list = try await FilterManager(api: fake).list()
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.first?.id, "Filter_9")
        XCTAssertEqual(list.first?.criteria.from, "a@b.com")
        XCTAssertEqual(list.first?.criteria.hasAttachment, true)
        XCTAssertEqual(list.first?.action.addLabelIds, ["L1"])
    }

    func testCreateSendsCriteriaActionAndReturnsServerID() async throws {
        let fake = FakeGmailAPI()
        let created = try await FilterManager(api: fake).create(
            MailFilter(criteria: .init(from: "boss@example.com"),
                       action: .init(addLabelIds: ["Label_5"])))
        XCTAssertEqual(created.id, "Filter_1")                 // server-assigned
        XCTAssertEqual(created.criteria.from, "boss@example.com")
        XCTAssertEqual(created.action.addLabelIds, ["Label_5"])
        XCTAssertEqual(fake.filters.count, 1)
        XCTAssertEqual(fake.filters.first?.criteria?.from, "boss@example.com")
    }

    func testDeleteHitsID() async throws {
        let fake = FakeGmailAPI()
        let mgr = FilterManager(api: fake)
        let created = try await mgr.create(MailFilter(criteria: .init(subject: "x")))
        let id = created.id!
        try await mgr.delete(filterID: id)
        XCTAssertTrue(fake.deletedFilterIDs.contains(id))
        XCTAssertTrue(fake.filters.isEmpty)
    }

    func testEditCreatesThenDeletesInOrder() async throws {
        let fake = FakeGmailAPI()
        let mgr = FilterManager(api: fake)
        let original = try await mgr.create(MailFilter(criteria: .init(from: "old@x.com"),
                                                       action: .init(addLabelIds: ["L1"])))
        let updated = try await mgr.edit(filterID: original.id!,
                                         to: MailFilter(criteria: .init(from: "new@x.com"),
                                                        action: .init(addLabelIds: ["L2"])))
        XCTAssertEqual(updated.id, "Filter_2")                 // new server id
        XCTAssertEqual(updated.criteria.from, "new@x.com")
        XCTAssertEqual(fake.deletedFilterIDs, ["Filter_1"])    // old deleted
        XCTAssertFalse(fake.filters.contains { $0.id == "Filter_1" })
        XCTAssertTrue(fake.filters.contains { $0.id == "Filter_2" })
        // Order proof: replacement created BEFORE the old one is deleted.
        XCTAssertEqual(fake.filterEvents, ["create:Filter_1", "create:Filter_2", "delete:Filter_1"])
    }

    func testWireRoundTripPreservesAllFields() async throws {
        let full = MailFilter(
            id: "Filter_7",
            criteria: .init(from: "a@b.com", to: "c@d.com", subject: "subj", query: "q",
                            negatedQuery: "nq", hasAttachment: true, excludeChats: false,
                            size: 1024, sizeComparison: "larger"),
            action: .init(addLabelIds: ["L1", "L2"], removeLabelIds: ["INBOX"], forward: "f@g.com"))
        XCTAssertEqual(MailFilter(wire: full.wire), full)   // every field survives domain->wire->domain
    }

    func testWireOmitsEmptyActionArrays() async throws {
        let empty = MailFilter(criteria: .init(subject: "x"))   // default empty action arrays
        XCTAssertNil(empty.wire.action?.addLabelIds)            // [] -> nil so they are omitted on encode
        XCTAssertNil(empty.wire.action?.removeLabelIds)
    }
}

/// A filter that does something Gmail's API does not model (GRE-203 follow-up, found via
/// `evidence/2026-09-23-gmail-templates.md`).
///
/// Editing a filter is create-then-delete, because Gmail publishes no update endpoint. So an edit is
/// a REBUILD from what we decoded — and Gmail's web UI offers actions its API does not expose,
/// "Send template" among them. Rebuilding such a filter drops the part we never saw, and the user
/// finds out when their auto-responder stops.
final class UnreproducibleFilterTests: XCTestCase {
    private func decodedAction(_ json: String) throws -> GmailFilter.Action {
        try JSONDecoder().decode(GmailFilter.Action.self, from: Data(json.utf8))
    }

    func testAnActionWeUnderstandCarriesNoUnknownKeys() throws {
        let a = try decodedAction(#"{"addLabelIds":["L1"],"removeLabelIds":["INBOX"]}"#)
        XCTAssertEqual(a.addLabelIds, ["L1"])
        XCTAssertTrue(a.unknownKeys.isEmpty)
    }

    /// `Decodable` drops an unmodelled key in silence, which is exactly the problem. The decoder now
    /// records what it could not understand instead.
    func testAnActionWeDoNotUnderstandIsRecordedRatherThanDropped() throws {
        let a = try decodedAction(#"{"addLabelIds":["L1"],"sendTemplate":"draft-7","somethingNew":true}"#)
        XCTAssertEqual(a.addLabelIds, ["L1"], "the parts we do understand still decode")
        XCTAssertEqual(a.unknownKeys, ["sendTemplate", "somethingNew"])
    }

    /// Never written back. It records what we could not read; sending it to Gmail would be inventing
    /// a field Gmail never gave us.
    func testTheUnknownKeysAreNotEncodedBack() throws {
        let a = try decodedAction(#"{"forward":"x@y.com","sendTemplate":"draft-7"}"#)
        let out = String(decoding: try JSONEncoder().encode(a), as: UTF8.self)
        XCTAssertTrue(out.contains("forward"))
        XCTAssertFalse(out.contains("sendTemplate"))
        XCTAssertFalse(out.contains("unknownKeys"))
    }

    /// The whole point: refuse, visibly, rather than succeed and quietly remove something from a
    /// live account.
    func testEditingSuchAFilterIsRefusedRatherThanSilentlyLosingTheAction() async throws {
        let api = FakeGmailAPI()
        let manager = FilterManager(api: api)
        var filter = MailFilter(id: "f1", criteria: .init(from: "a@b.com"),
                                action: .init(addLabelIds: ["L1"]))
        filter.action.unreproducible = ["sendTemplate"]

        do {
            _ = try await manager.edit(filterID: "f1", to: filter)
            XCTFail("the edit went ahead and deleted the original")
        } catch let error as FilterManager.UnreproducibleFilter {
            XCTAssertEqual(error.actions, ["sendTemplate"])
            XCTAssertTrue(error.errorDescription?.contains("Gmail") == true,
                          "the message must say where the user CAN edit it")
        }
        XCTAssertTrue(api.deletedFilterIDs.isEmpty, "the original was deleted despite the refusal")
    }

    /// The same for what a filter MATCHES: rebuilt without a condition, it would match more mail.
    func testACriterionWeDoNotUnderstandStopsTheEditToo() async throws {
        let wire = try JSONDecoder().decode(GmailFilter.self, from: Data(
            #"{"id":"f1","criteria":{"from":"a@b.com","size":5,"listId":"x"},"action":{"addLabelIds":["L1"]}}"#.utf8))
        XCTAssertEqual(wire.criteria?.size, 5)
        let filter = MailFilter(wire: wire)
        XCTAssertEqual(filter.action.unreproducible, ["listId"])
        let api = FakeGmailAPI()
        do {
            _ = try await FilterManager(api: api).edit(filterID: "f1", to: filter)
            XCTFail("the edit dropped a condition")
        } catch is FilterManager.UnreproducibleFilter {}
        XCTAssertTrue(api.filterEvents.isEmpty)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(wire), as: UTF8.self).contains("unknownKeys"))
    }

    /// Whichever half fails, Gmail still holds a filter: the original, or the original and its replacement.
    func testAFailureInEitherHalfNeverLosesTheFilter() async throws {
        struct Refused: Error {}
        let filter = MailFilter(id: "f1", criteria: .init(from: "b@b.com"), action: .init(addLabelIds: ["L1"]))
        for failsOnCreate in [true, false] {
            let api = FakeGmailAPI()
            api.filters = [GmailFilter(id: "f1", criteria: .init(from: "a@b.com"), action: .init(addLabelIds: ["L1"]))]
            if failsOnCreate { api.createFilterError = Refused() } else { api.deleteFilterError = Refused() }
            do {
                _ = try await FilterManager(api: api).edit(filterID: "f1", to: filter)
                XCTFail("the failure was swallowed")
            } catch is Refused {}
            XCTAssertTrue(api.filters.contains { $0.id == "f1" })
            XCTAssertEqual(api.filters.count, failsOnCreate ? 1 : 2)
        }
    }

    func testAnOrdinaryFilterStillEdits() async throws {
        let api = FakeGmailAPI()
        let manager = FilterManager(api: api)
        let filter = MailFilter(id: "f1", criteria: .init(from: "a@b.com"), action: .init(addLabelIds: ["L1"]))
        _ = try await manager.edit(filterID: "f1", to: filter)
        XCTAssertEqual(api.deletedFilterIDs, ["f1"])
    }
}
