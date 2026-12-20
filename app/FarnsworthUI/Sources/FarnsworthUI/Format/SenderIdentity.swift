import MailStore

/// What the sender token copies (GRE-480).
///
/// Pure, so the two Copy items are testable: the menu that calls them is view code that no test can
/// drive, and the interesting part is the formatting, not the pasteboard.
enum SenderIdentity {
    /// Copy Address.
    static func address(name: String, address: String) -> String { address }

    /// Copy Name and Address, RFC 5322 formatted.
    ///
    /// Formatting goes through the foundation `AddressParser` rather than string interpolation, so a
    /// name carrying a comma is quoted and round-trips as ONE address instead of splitting into two the
    /// next time anything parses it. That naive split is the defect GRE-288a was filed for.
    ///
    /// A sender with no display name, or whose display name IS its address (which is what
    /// `DisplayName.from` returns when a header carries no name), copies the bare address rather than
    /// reading "a@b.com <a@b.com>".
    static func nameAndAddress(name: String, address: String) -> String {
        guard !name.isEmpty, name != address else { return address }
        return AddressParser.format([EmailAddress(name: name, email: address)])
    }

    /// The name the open message's header shows beside `address`, or nil when the address should stand
    /// alone (review 2026-12-18, 7 #3).
    ///
    /// The name is whatever the sender wrote, so `"alerts@bank.example" <x@evil.example>` would put a
    /// bank's address in bold beside the real one in gray. A name holding any address but the real one is
    /// therefore not shown here; the token's tooltip and menu still carry it. With no address to show
    /// instead, the name stays.
    ///
    /// This is a courtesy, not the guarantee: look-alikes are endless and some will pass. The guarantee is
    /// `MessageView.senderLine`, which never cuts the real address short whatever the name says.
    static func headerName(name: String, address: String) -> String? {
        let shown = withoutReordering(name)
        guard !address.isEmpty else { return shown }
        let real = comparable(address)
        let claimsAnother = comparable(name).matches(of: addressLike).contains { $0.output != real }
        return claimsAnother ? nil : shown
    }

    /// `nameAndAddress` for the tooltip and VoiceOver, where the two share one line of text.
    static func tooltip(name: String, address: String) -> String {
        nameAndAddress(name: withoutReordering(name), address: withoutReordering(address))
    }

    /// The text without bidi embeddings, overrides and isolates (U+202A-202E, U+2066-2069), each of which
    /// can turn around what follows it, an address included. Everything else stays as written: the marks
    /// (U+200E, U+200F) belong in Hebrew and Arabic names, and the joiners in emoji, Persian and Indic ones.
    static func withoutReordering(_ s: String) -> String {
        let kept = s.unicodeScalars.filter { !(0x202A...0x202E).contains($0.value) && !(0x2066...0x2069).contains($0.value) }
        return kept.count == s.unicodeScalars.count ? s : String(String.UnicodeScalarView(kept))
    }

    /// A copy to look for addresses in, never to show: what the eye cannot see is dropped (controls, format
    /// characters, variation selectors, fillers), width and compatibility forms become the plain letter,
    /// "@" or ".", and the ideographic full stop, which a host name treats as a dot, becomes one.
    private static func comparable(_ s: String) -> String {
        func visible(_ s: String) -> String {
            String(String.UnicodeScalarView(s.unicodeScalars.filter {
                !UnsubscribeOffer.isHidden($0) && !$0.properties.isDefaultIgnorableCodePoint
            }))
        }
        // Dropped again afterwards: a compatibility form can turn into a filler (U+FFA0 into U+1160).
        return visible(visible(s).precomposedStringWithCompatibilityMapping)
            .replacingOccurrences(of: "\u{3002}", with: ".")
            .lowercased()
    }

    /// Something@something.something. `Sales @ Acme` is not one. By scalar, not by character: a mark after
    /// the "@" or the dot would otherwise make it a different character.
    private static var addressLike: Regex<Substring> {
        /[^\s<>()\[\]"',;:@]+@[^\s<>()\[\]"',;:]+\.[^\s<>()\[\]"',;:.]+/.matchingSemantics(.unicodeScalar)
    }
}
