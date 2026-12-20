import Foundation

/// Nothing in an email takes typing (founder, 2026-10-14), held by the email view itself rather than by
/// matching text: `EmailSanitizer` rewrites `user-modify:`, but HTML decodes character references inside
/// an attribute (`user-modify&#58;`) and CSS decodes escapes (`user-modif\79 :`), so a sender can spell
/// it past any pattern (security review, 2026-11-02). This runs in the email view's isolated world (page
/// JavaScript stays off) and pins EVERY element read-only with an inline `!important`, which no style
/// sheet of the sender's can beat and which replaces their own inline declaration. Every element, not
/// only those editable now: a rule that applies later (`:focus`, `:hover`) would pass a check made here.
/// Shadow content is out of reach of `querySelectorAll`; the sanitizer breaks `shadowroot` so no
/// declarative shadow root attaches, and with page JavaScript off nothing else can attach one.
enum EmailReadOnly {
    /// Runs at document end, AFTER the quote fold (which creates spans; its later show/hide creates
    /// none) and before the height is posted.
    /// Writes only, no style reads in between, so one style recalculation however large the email.
    static let script = #"""
    (() => {
      // The document's own method, taken from its prototype: a sender's <img name="querySelectorAll">
      // shadows `document.querySelectorAll` in every world (named properties on Document).
      for (const el of Document.prototype.querySelectorAll.call(document, '*')) {
        try { el.style.setProperty('-webkit-user-modify', 'read-only', 'important'); } catch (e) {}
      }
    })();
    """#
}
