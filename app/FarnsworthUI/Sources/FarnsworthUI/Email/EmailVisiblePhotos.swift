import Foundation

/// Which of an email's photos the reading pane actually drew (GRE-553), so a reply or forward quotes
/// none it did not (security review M1's class: a reply must not re-send what the reader never saw).
/// Asked of the email view itself, so a hidden ancestor, an off-screen or zero-height container or a
/// covering element are seen as the reader saw them. An extra restriction on the HTML rules, never a
/// replacement (`RichTextImport`): those shut out style sheets, whose pseudo-elements and shadows can
/// cover a photo where no hit test looks.
///
/// Runs in the email view's isolated world, like the selection read (`EmailSelection`): page
/// JavaScript stays off, and no web view setting changes. Each photo is known by the fragment
/// `InlineImageHTML.rewrite` put on its `data:` URI (`InlineImageHTML.mark`), which no sender can write.
///
/// A photo folded away with the quoted history counts as drawn: the fold is this app's, one click
/// opens it, and the quote's words are carried regardless. The fold is opened for the check and put
/// back in the same script, so nothing is painted in between.
///
/// Drawn means all of: loaded; at least 8 points each way; `checkVisibility` (display, visibility,
/// opacity, content-visibility); every ancestor's opacity multiplying to at least 0.9 and none of them
/// filtered, masked, clipped or blended; and five points across it hit-testing to the photo itself, with
/// every element's `pointer-events` forced on for the test so a see-through cover is still a cover; and
/// no element anywhere with a box or text shadow or an outline, which paint over neighbours where a
/// hit test does not reach. A
/// photo is scrolled into the view for the test (the view is only as tall as the folded email); one
/// no scrolling reaches, or under another element, fails it. Each rule fails closed.
enum EmailVisiblePhotos {
    /// `mark` is the message's own (`InlineImageHTML.mark`), hex only.
    static func script(mark: String) -> String { #"""
    (() => {
      const MARK = '\#(mark).';
      const D = Document.prototype;
      // The document's own members, from its prototype: a sender's <img name="body"> or
      // name="elementFromPoint" shadows them on `document` in every world.
      const body = Object.getOwnPropertyDescriptor(D, 'body').get.call(document);
      // Only the photos this app inlined, known by the mark; with none, nothing below is worth doing.
      const marked = [...(body ? body.getElementsByTagName('img') : [])].filter(img => {
        const src = img.getAttribute('src') || '';
        const at = src.lastIndexOf('#');
        return at >= 0 && src.startsWith(MARK, at + 1);
      });
      if (marked.length === 0) return [];
      const all = D.querySelectorAll.call(document, '*');
      for (const el of all) {
        const cs = getComputedStyle(el);
        if (cs.boxShadow !== 'none' || cs.textShadow !== 'none' ||
            (cs.outlineStyle !== 'none' && parseFloat(cs.outlineWidth) > 0)) return [];
      }
      const hit = (x, y) => D.elementFromPoint.call(document, x, y);
      const fold = window.__fwQuote;
      const folded = !!(fold && fold.hidden && window.__fwQuoteSetHidden);
      const saved = [];
      const out = [];
      const sx = window.scrollX, sy = window.scrollY;
      try {
        if (folded) window.__fwQuoteSetHidden(false);
        for (const el of all) {
          saved.push([el, el.getAttribute('style')]);
          try { el.style.setProperty('pointer-events', 'auto', 'important'); } catch (e) {}
        }
        for (const img of marked) {
          const src = img.getAttribute('src');
          const at = src.lastIndexOf('#');
          if (!img.complete || img.naturalWidth === 0) continue;
          let r = img.getBoundingClientRect();
          if (!(r.width >= 8 && r.height >= 8)) continue;
          // The view is only as tall as what it shows, so an opened fold runs past its bottom: bring the
          // photo into the view to test it. A place no scrolling reaches (above or left of the page)
          // stays out of view and fails the hit test.
          const vw = window.innerWidth, vh = window.innerHeight;
          if (r.top < 0 || r.left < 0 || r.bottom > vh || r.right > vw) {
            window.scrollTo(window.scrollX + r.left, window.scrollY + r.top);
            r = img.getBoundingClientRect();
          }
          const left = Math.max(r.left, 0), top = Math.max(r.top, 0);
          const width = Math.min(r.right, vw) - left, height = Math.min(r.bottom, vh) - top;
          if (!(width >= 8 && height >= 8)) continue;
          if (typeof img.checkVisibility !== 'function' ||
              !img.checkVisibility({ opacityProperty: true, visibilityProperty: true, contentVisibilityAuto: true })) continue;
          let opacity = 1, plain = true;
          for (let e = img; e && plain; e = e.parentElement) {
            const cs = getComputedStyle(e);
            opacity *= parseFloat(cs.opacity);
            const mask = cs.maskImage || cs.webkitMaskImage || 'none';
            plain = cs.filter === 'none' && cs.clipPath === 'none' && mask === 'none' &&
                    (cs.mixBlendMode || 'normal') === 'normal';
          }
          if (!plain || !(opacity >= 0.9)) continue;
          const points = [[0.5, 0.5], [0.25, 0.25], [0.75, 0.25], [0.25, 0.75], [0.75, 0.75]];
          if (!points.every(([fx, fy]) => hit(left + width * fx, top + height * fy) === img)) continue;
          out.push(src.slice(at + 1 + MARK.length));
        }
      } finally {
        for (const [el, style] of saved) {
          if (style === null) el.removeAttribute('style'); else el.setAttribute('style', style);
        }
        if (folded) window.__fwQuoteSetHidden(true);
        window.scrollTo(sx, sy);
      }
      return out;
    })();
    """# }

    /// The Content-IDs the script returned, decoded; nil when it did not return a list of strings.
    static func contentIDs(_ result: Any?) -> Set<String>? {
        guard let list = result as? [Any] else { return nil }
        var ids = Set<String>()
        for item in list {
            guard let encoded = item as? String, let id = encoded.removingPercentEncoding else { return nil }
            ids.insert(id)
        }
        return ids
    }
}
