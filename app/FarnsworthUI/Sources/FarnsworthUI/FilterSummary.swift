import Foundation

/// One line describing what a filter does, for the list in Settings (GRE-203's UI half).
///
/// Gmail's own filter list shows the raw criteria as `from:(x) ` and the actions as a comma list,
/// which reads like the API. This says it as a sentence instead, because the point of the pane is to
/// let someone check at a glance that a filter still does what they meant.
public enum FilterSummary {
    /// "From lee@x.com with an attachment" — or "Every message" for a filter that somehow matches
    /// nothing in particular, which Gmail will not accept but a half-built draft can be.
    public static func matches(_ spec: MailFilterSpec) -> String {
        var parts: [String] = []
        if !spec.from.trimmed.isEmpty { parts.append("from \(spec.from.trimmed)") }
        if !spec.to.trimmed.isEmpty { parts.append("to \(spec.to.trimmed)") }
        if !spec.subject.trimmed.isEmpty { parts.append("subject \(spec.subject.trimmed)") }
        if !spec.hasWords.trimmed.isEmpty { parts.append("containing \(spec.hasWords.trimmed)") }
        if !spec.doesNotHave.trimmed.isEmpty { parts.append("without \(spec.doesNotHave.trimmed)") }
        if spec.hasAttachment { parts.append("with an attachment") }
        if let size = spec.size, size > 0 {
            let shown = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .binary)
            parts.append("\(spec.sizeComparison == "smaller" ? "smaller" : "larger") than \(shown)")
        }
        guard !parts.isEmpty else { return "Every message" }
        return "Mail " + list(parts)
    }

    /// "apply Mercury, skip the Inbox and mark it read". Label IDS are resolved to names, because an
    /// id is not something anyone recognises — and a label deleted since the filter was made resolves
    /// to nothing, so it is named as missing rather than shown as a raw id.
    public static func does(_ spec: MailFilterSpec, labelNames: [String: String]) -> String {
        var parts: [String] = []
        for action in FilterAction.allCases where action.isOn(in: spec) {
            parts.append(action.title.lowercased())
        }
        // SPAM is a system label the checkboxes do not offer, but a block adds it (GRE-577), and so
        // can a filter made in Gmail web. Named, rather than read as a label that no longer exists.
        if spec.addLabelIds.contains("SPAM") { parts.append("send it to Spam") }
        for id in spec.userLabelIds {
            parts.append("apply \(labelNames[id] ?? "a label that no longer exists")")
        }
        // Two things Gmail's own form offers and this pane does not edit. Unnamed, they read as a missing
        // label and as a filter that does nothing, in the question asked before deleting it.
        for id in spec.addLabelIds {
            if let category = MailFilterSpec.categoryNames[id] { parts.append("categorize it as \(category)") }
        }
        if spec.removeLabelIds.contains("IMPORTANT") { parts.append("never mark it as important") }
        for id in spec.removeLabelIds {
            if let name = labelNames[id] { parts.append("remove \(name)") }
        }
        if let forward = spec.forward, !forward.isEmpty { parts.append("forward it to \(forward)") }
        guard !parts.isEmpty else {
            let empty = spec.addLabelIds.isEmpty && spec.removeLabelIds.isEmpty && spec.unreproducible.isEmpty
            return empty ? "does nothing yet" : "does something Farnsworth can't show"
        }
        return list(parts)
    }

    /// The line under a filter that does more than this pane can show or change, or nil (GRE-577
    /// review I2). Two cases, because they differ in what the user can do here: an action the API does
    /// not model cannot survive an edit at all, so Edit… is not offered and this says where to go; the
    /// other extras are kept through an edit. No raw API key names: they mean nothing to anyone.
    public static func gmailOnlyNote(_ spec: MailFilterSpec) -> String? {
        if !spec.isEditableHere {
            return "Does something Farnsworth can't show. Edit this filter in Gmail."
        }
        if spec.hasSettingsMadeInGmail {
            return "Also has settings made in Gmail that Farnsworth keeps but cannot edit."
        }
        return nil
    }

    /// The whole line.
    public static func describe(_ spec: MailFilterSpec, labelNames: [String: String]) -> String {
        "\(matches(spec)) → \(does(spec, labelNames: labelNames))"
    }

    /// "a", "a and b", "a, b and c". An Oxford-comma-free list, matching the rest of the interface.
    private static func list(_ parts: [String]) -> String {
        switch parts.count {
        case 0: return ""
        case 1: return parts[0]
        case 2: return "\(parts[0]) and \(parts[1])"
        default: return parts.dropLast().joined(separator: ", ") + " and " + parts[parts.count - 1]
        }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
