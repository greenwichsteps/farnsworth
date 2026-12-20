/// The letter avatar's initial and colour (GRE-447 spec §9.1). Pure, so both are pinned by tests.
enum AvatarStyle {
    /// Eight hues, each at least 5:1 against the white initial. `AvatarStyleTests` recomputes the
    /// contrast from these values rather than trusting the spec's table.
    static let palette: [DSColor] = [
        .hex("#C5221F"), .hex("#B35309"), .hex("#1E7E34"), .hex("#00796B"),
        .hex("#1967D2"), .hex("#4338CA"), .hex("#7B1FA2"), .hex("#C2185B"),
    ]

    /// The first letter of the display name, then of the address, else "?". Quotes, punctuation,
    /// digits and emoji are skipped, so `"Doe, John"` gives D and `123 Corp` gives C.
    static func initial(name: String, address: String) -> String {
        for source in [name, address] {
            if let letter = source.first(where: \.isLetter) { return String(letter).uppercased() }
        }
        return "?"
    }

    /// An index into `palette`: FNV-1a 32-bit over the lowercased address's UTF-8 bytes.
    ///
    /// Never `hashValue`. Swift seeds it randomly per process, so every avatar would change colour on
    /// every launch, and nothing would fail because it is stable within one run.
    static func colorIndex(for address: String) -> Int {
        var hash: UInt32 = 2_166_136_261
        for byte in address.lowercased().utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        return Int(hash % UInt32(palette.count))
    }

    static func color(for address: String) -> DSColor { palette[colorIndex(for: address)] }
}
