import Foundation

/// The keyboard rules of a recipient field's own suggestion list (GRE-532), apart from any view so
/// they are tested without a window. The platform's list (`textInputSuggestions`) could not be made
/// wider than macOS chose, so long addresses ran past its edge; this list is drawn by the app and
/// gives back what the platform's gave for free.
///
/// The first suggestion is highlighted as soon as there are any, so Return or Tab takes it, as in
/// Gmail and another Mac mail app, except when a whole address is typed and the first is not that address.
/// Escape hides the list until the text changes again.
struct SuggestionNavigation: Equatable {
    private(set) var items: [RecipientSuggestion] = []
    private(set) var highlighted: Int?
    /// The field text Escape was pressed at: nothing is offered again until the text differs.
    private var dismissedAt: String?

    var isShowing: Bool { !items.isEmpty }

    /// New suggestions for `text`. The highlight stays on the same suggestion when it is still offered.
    mutating func update(_ suggestions: [RecipientSuggestion], for text: String) {
        if let dismissedAt, dismissedAt == text { items = []; highlighted = nil; return }
        dismissedAt = nil
        let kept = highlighted.flatMap { items.indices.contains($0) ? items[$0].id : nil }
        items = suggestions
        highlighted = items.isEmpty ? nil : (kept.flatMap { id in items.firstIndex { $0.id == id } } ?? 0)
        // A whole address typed (review 3-compose-send #6): Return and Tab keep it. Only the same
        // address is highlighted (it ranks first, and taking it adds the name); a different one, such
        // as a longer address the typed one is a prefix of, is never taken without the arrow keys.
        if let typed = RecipientSuggestions.completeTypedAddress(in: text), !items.isEmpty {
            highlighted = items[0].address == typed ? 0 : nil
        }
    }

    /// Down (1) or up (-1), stopping at either end. False when there is no list, so the key does what
    /// it does in any text field.
    mutating func move(_ delta: Int) -> Bool {
        guard isShowing else { return false }
        highlighted = min(max((highlighted ?? -1) + delta, 0), items.count - 1)
        return true
    }

    /// The highlighted suggestion, taken: the field's new text. Nil when nothing is offered.
    mutating func accept() -> String? {
        guard let i = highlighted, items.indices.contains(i) else { return nil }
        return choose(i)
    }

    /// A clicked suggestion, taken.
    mutating func choose(_ index: Int) -> String? {
        guard items.indices.contains(index) else { return nil }
        let completion = items[index].completion
        items = []; highlighted = nil
        return completion
    }

    /// Escape, at `text`. False when there was no list to hide.
    mutating func dismiss(at text: String) -> Bool {
        guard isShowing else { return false }
        items = []; highlighted = nil; dismissedAt = text
        return true
    }

    /// Focus left the field.
    mutating func close() { items = []; highlighted = nil; dismissedAt = nil }
}
