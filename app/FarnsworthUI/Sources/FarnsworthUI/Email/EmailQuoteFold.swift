import Foundation

/// Folding a received email's quoted history in the rendered DOM (GRE-275), in the email view's isolated
/// world: page JavaScript stays off, and nothing here runs in the page's world. Replaces the string cut
/// `QuotedText.trimHTML` made. See app/gre-275-quote-detection-design.md.
enum EmailQuoteFold {
    static let messageName = "quote"

    /// Runs at document end, BEFORE the height script: finds the cut, folds from it to the end, and
    /// posts whether there is a quote to show.
    static let script = #"""
    (() => {
      const MARKERS = ['div.gmail_quote', 'blockquote.gmail_quote', 'blockquote[type="cite"]', '#divRplyFwdMsg', '#appendonsend'];
      // The DOCUMENT's own methods and body, taken from its prototype: a sender's <img name="body"> or
      // name="createRange" shadows `document.body` / `document.createRange` in every world (named
      // properties on Document), which would make this throw or read the image as the body.
      const D = Document.prototype;
      const body = Object.getOwnPropertyDescriptor(D, 'body').get.call(document);
      const newRange = () => D.createRange.call(document);
      const newSpan = () => D.createElement.call(document, 'span');
      const state = { nodes: [], texts: [], saved: new Map() };
      window.__fwQuote = state;
      const precedes = (a, b) => !!(a.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING);
      const meaningful = (range) => {
        const frag = range.cloneContents();
        frag.querySelectorAll('style,script,title,template').forEach(e => e.remove());
        // Text or media only: a range clones the ANCESTORS it partly contains, so a table that merely
        // wraps the quote would otherwise count as content and fold the message to nothing.
        return frag.textContent.trim().length > 0 || frag.querySelector('img,video,svg,canvas') !== null;
      };
      const before = (node) => { const r = newRange(); r.setStart(body, 0); r.setEndBefore(node); return meaningful(r); };
      const after = (node) => { const r = newRange(); r.setStartAfter(node); r.setEnd(body, body.childNodes.length); return meaningful(r); };
      const find = () => {
        if (body.querySelector('div[data-fw-inline]')) return null;
        let cut = null;
        for (const sel of MARKERS) {
          const el = body.querySelector(sel);
          if (el && (cut === null || precedes(el, cut))) cut = el;
        }
        if (cut === null) {
          const top = [...body.querySelectorAll('blockquote')].filter(b => !b.parentElement.closest('blockquote'));
          const last = top[top.length - 1];
          // A quote the sender made on purpose with this app's Quote button (GRE-551) is theirs to show.
          if (last && !last.hasAttribute('data-fw-quote') && !after(last)) cut = last;
        }
        if (cut && !before(cut)) return null;
        return cut;
      };
      const collect = (cut) => {
        const nodes = [cut];
        for (let n = cut; n && n !== body; n = n.parentNode) {
          for (let s = n.nextSibling; s; ) {
            const next = s.nextSibling;
            if (s.nodeType === Node.TEXT_NODE && s.data.trim()) {
              const span = newSpan();
              s.parentNode.insertBefore(span, s); span.appendChild(s); nodes.push(span);
            } else if (s.nodeType === Node.TEXT_NODE && s.data.length > 0) {
              // White space only: emptied while folded rather than wrapped (a span would be an invalid
              // child in a table), or it shows as blank lines where white space is preserved (<pre>).
              state.texts.push([s, s.data]);
            } else if (s.nodeType === Node.ELEMENT_NODE) {
              nodes.push(s);
            }
            s = next;
          }
        }
        return nodes;
      };
      window.__fwQuoteSetHidden = (hidden) => {
        state.hidden = hidden;
        for (const el of state.nodes) {
          if (hidden) {
            if (!state.saved.has(el)) state.saved.set(el, [el.style.getPropertyValue('display'), el.style.getPropertyPriority('display')]);
            el.style.setProperty('display', 'none', 'important');
          } else if (state.saved.has(el)) {
            const [value, priority] = state.saved.get(el);
            if (value) el.style.setProperty('display', value, priority); else el.style.removeProperty('display');
          }
        }
        for (const [text, data] of state.texts) text.data = hidden ? '' : data;
      };
      const cut = find();
      if (cut) { state.nodes = collect(cut); window.__fwQuoteSetHidden(true); }
      window.webkit.messageHandlers.quote.postMessage(state.nodes.length > 0);
    })();
    """#

    /// Shows or hides the fold and evaluates to the body's new height. In the isolated world only.
    static func setHidden(_ hidden: Bool) -> String {
        "(window.__fwQuoteSetHidden && window.__fwQuoteSetHidden(\(hidden)), \(EmailWebView.bodyHeight))"
    }
}
