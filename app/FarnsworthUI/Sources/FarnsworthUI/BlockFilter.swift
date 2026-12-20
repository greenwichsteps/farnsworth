import Foundation

/// Which Gmail filters are blocks (GRE-577).
///
/// A block is an ordinary Gmail filter, so it lives in Gmail and works on every client (A-001): there
/// is no local list of blocked senders. The blocked set is DERIVED from the account's filters, and this
/// is the one rule that derives it.
///
/// **A filter is a block of an address exactly when it matches that one address and nothing else, and
/// does exactly "add TRASH" (Gmail web's "Delete it"), optionally also removing INBOX, and nothing
/// else.** Trash, not Spam: Gmail's filter API refuses SPAM ("Invalid label SPAM in AddLabelIds", live
/// on the Mac mini, 2026-11-09), so the founder chose Trash (same day). Whoever made it, Farnsworth or Gmail web:
/// a filter of that shape does precisely what a block does, so Unblock deleting it is what Unblock
/// means. Anything one field different (a second criterion, another label, a forward, an action the
/// API does not model) is the user's own filter and is never a candidate for deletion.
public enum BlockFilter {
    /// The lowercased address `spec` blocks, or nil when it is not a block.
    public static func address(of spec: MailFilterSpec) -> String? {
        let from = spec.from.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isBlockableAddress(from),
              spec.to.isBlank, spec.subject.isBlank, spec.hasWords.isBlank, spec.doesNotHave.isBlank,
              !spec.hasAttachment, spec.size == nil, spec.sizeComparison == nil, spec.excludeChats != true,
              spec.forward == nil, spec.unreproducible.isEmpty,
              spec.addLabelIds == ["TRASH"],
              spec.removeLabelIds.isEmpty || spec.removeLabelIds == ["INBOX"]
        else { return nil }
        return from.lowercased()
    }

    /// A single bare address, by ALLOWLIST (GRE-577 security ruling): the address becomes the filter's
    /// `from` criterion, which Gmail reads with its search syntax, so anything that syntax could read as
    /// more than one sender (`OR`, `|`, a leading `-`, braces, `?`, `~`, quotes, spaces) must never reach
    /// it. A denylist misses whichever operator it forgot; this accepts only a strict addr-spec subset:
    ///
    /// - local part: `a-z 0-9 . _ + = -`, not starting with `-` or `.`, not ending with `.`, no `..`;
    /// - domain: dot-separated labels of `a-z 0-9 -`, none starting or ending with `-`, the last one
    ///   letters only and at least two long.
    ///
    /// Case-insensitive (checked on the lowercased address). Rare legal addresses with other characters
    /// (`o'brien@`, quoted local parts) are refused: Block is simply not offered for them, which is the
    /// safe failure. Block is offered only for an address that passes, so every block Farnsworth writes
    /// is one it recognises again afterwards and Unblock can always find it.
    public static func isBlockableAddress(_ s: String) -> Bool {
        let lower = s.lowercased()
        let parts = lower.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let local = parts[0], domain = parts[1]
        let localChars = Set("abcdefghijklmnopqrstuvwxyz0123456789._+=-")
        guard !local.isEmpty, local.allSatisfy(localChars.contains),
              local.first != "-", local.first != ".", local.last != ".", !local.contains("..")
        else { return false }
        let labelChars = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2,
              labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy(labelChars.contains)
                                  && $0.first != "-" && $0.last != "-" }),
              let tld = labels.last, tld.count >= 2, tld.allSatisfy({ $0.isLetter && $0.isASCII })
        else { return false }
        return true
    }

    /// The filter Block creates: from this address, add TRASH, which is the filter Gmail web makes for
    /// "Delete it" (founder, 2026-11-09: blocked mail goes to Trash).
    public static func spec(blocking address: String, accountId: String) -> MailFilterSpec {
        MailFilterSpec(accountId: accountId, from: address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                       addLabelIds: ["TRASH"])
    }
}

private extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}
