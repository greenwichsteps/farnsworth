import XCTest
import CryptoKit
@testable import FarnsworthUI

/// The relay signs `v1.<payload>` with Ed25519 (relay/src/entitlement.ts); the app verifies it with the public key it
/// ships. Tests sign with their own key and pass the public half through `publicKey:`.
final class EntitlementTests: XCTestCase {
    private let key = Curve25519.Signing.PrivateKey()

    private func b64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func token(kind: String = "subscription", deviceId: String = "dev-1", through: Int = 1_800_000_000_000,
                       issued: Int = 1_700_000_000_000, signer: Curve25519.Signing.PrivateKey? = nil) throws -> String {
        let json = "{\"kind\":\"\(kind)\",\"deviceId\":\"\(deviceId)\",\"through\":\(through),\"issued\":\(issued)}"
        let input = "v1." + b64url(Data(json.utf8))
        let sig = try (signer ?? key).signature(for: Data(input.utf8))
        return input + "." + b64url(sig)
    }

    func testRoundTrip() throws {
        let e = Entitlement.verify(try token(), deviceId: "dev-1", publicKey: key.publicKey)
        XCTAssertEqual(e?.kind, .subscription)
        XCTAssertEqual(e?.deviceId, "dev-1")
        XCTAssertEqual(e?.through, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(e?.issued, Date(timeIntervalSince1970: 1_700_000_000))
    }

    func testTrialKind() throws {
        let e = Entitlement.verify(try token(kind: "trial"), deviceId: "dev-1", publicKey: key.publicKey)
        XCTAssertEqual(e?.kind, .trial)
    }

    /// Review Focus 3: a token copied from another Mac is none.
    func testAnotherDevicesTokenIsNil() throws {
        XCTAssertNil(Entitlement.verify(try token(deviceId: "dev-2"), deviceId: "dev-1", publicKey: key.publicKey))
    }

    func testTamperedPayloadIsNil() throws {
        let parts = try token().split(separator: ".").map(String.init)
        let forged = "{\"kind\":\"subscription\",\"deviceId\":\"dev-1\",\"through\":4102444800000,\"issued\":1}"
        let t = "v1." + b64url(Data(forged.utf8)) + "." + parts[2]
        XCTAssertNil(Entitlement.verify(t, deviceId: "dev-1", publicKey: key.publicKey))
    }

    func testSignedByAnotherKeyIsNil() throws {
        let t = try token(signer: Curve25519.Signing.PrivateKey())
        XCTAssertNil(Entitlement.verify(t, deviceId: "dev-1", publicKey: key.publicKey))
    }

    func testBadFormatsAreNil() throws {
        let good = try token()
        let parts = good.split(separator: ".").map(String.init)
        for bad in ["", "garbage", "v1.a", "v2.\(parts[1]).\(parts[2])", good + ".x", "v1.\(parts[1]).!!!", "v1.!!!.\(parts[2])"] {
            XCTAssertNil(Entitlement.verify(bad, deviceId: "dev-1", publicKey: key.publicKey), bad)
        }
    }

    func testUnknownKindWithGoodSignatureIsNil() throws {
        XCTAssertNil(Entitlement.verify(try token(kind: "lifetime"), deviceId: "dev-1", publicKey: key.publicKey))
    }

    /// The public half of the relay's ENTITLEMENT_SIGNING_KEY, as `wrangler secret put` printed it
    /// on 2026-12-09 (relay/RUNBOOK.md, Subscription step 1). A new key pair must change both.
    func testTheShippedPublicKeyIsTheRelays() {
        XCTAssertEqual(Curve25519.Signing.PublicKey.farnsworth.rawRepresentation.base64EncodedString(),
                       "s1bawd9sudlX0MrzUilTQvIWPW1nTM2cyql11y9HToU=")
    }
}
