import Foundation
import CryptoKit

/// The relay's signed statement that this Mac may use closed-app notifications until `through`
/// (relay/src/entitlement.ts). Token layout: `v1.<payload>.<signature>`, both parts base64url without padding;
/// the signature is Ed25519 over the ASCII bytes `v1.<payload>`; the payload is JSON
/// `{kind, deviceId, through, issued}` with millisecond timestamps.
struct Entitlement: Equatable, Sendable {
    enum Kind: String, Sendable { case trial, subscription }

    let kind: Kind
    let deviceId: String
    let through: Date
    let issued: Date

    /// Nil for a bad format, a bad signature, or another Mac's device id (a token moved here by hand
    /// must count as none). The signature is checked over the received payload bytes before they are decoded.
    static func verify(
        _ token: String,
        deviceId: String,
        publicKey: Curve25519.Signing.PublicKey = .farnsworth
    ) -> Entitlement? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, parts[0] == "v1",
              let payload = decodeBase64URL(parts[1]),
              let signature = decodeBase64URL(parts[2]),
              publicKey.isValidSignature(signature, for: Data("v1.\(parts[1])".utf8)),
              let wire = try? JSONDecoder().decode(Wire.self, from: payload),
              let kind = Kind(rawValue: wire.kind),
              wire.deviceId == deviceId
        else { return nil }
        return Entitlement(
            kind: kind,
            deviceId: wire.deviceId,
            through: Date(timeIntervalSince1970: wire.through / 1000),
            issued: Date(timeIntervalSince1970: wire.issued / 1000)
        )
    }

    private struct Wire: Decodable {
        let kind: String
        let deviceId: String
        let through: Double
        let issued: Double
    }

    private static func decodeBase64URL(_ s: String) -> Data? {
        guard s.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        var b64 = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        return Data(base64Encoded: b64)
    }
}

extension Curve25519.Signing.PublicKey {
    /// The relay's entitlement public key: the public half of its ENTITLEMENT_SIGNING_KEY secret,
    /// made 2026-12-09 (relay/RUNBOOK.md, Subscription step 1). A new key pair invalidates every
    /// token already issued, and every shipped app then needs the new public key here.
    static let farnsworth: Curve25519.Signing.PublicKey = {
        let bytes: [UInt8] = [
            0xb3, 0x56, 0xda, 0xc1, 0xdf, 0x6c, 0xb9, 0xd9, 0x57, 0xd0, 0xca, 0xf3, 0x52, 0x29, 0x53, 0x42,
            0xf2, 0x16, 0x3d, 0x6d, 0x67, 0x4c, 0xcd, 0x9c, 0xca, 0xa9, 0x75, 0xd7, 0x2f, 0x47, 0x4e, 0x85,
        ]
        // A 32-byte value is always a valid Ed25519 public key encoding, so this cannot fail.
        return try! Curve25519.Signing.PublicKey(rawRepresentation: bytes)
    }()
}
