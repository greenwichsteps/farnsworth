/// The WKContentRuleList JSON that blocks every remote subresource load from email
/// content (tracking pixels, remote images, remote CSS/JS/fonts, mixed content).
/// `document` is blocked only in a CHILD frame (the message body is the top frame's document load).
/// This is one of two independent remote guards; the injected CSP is the other. Frames and `ping`
/// (security review H1) were the CSP's alone until 2026-12-08; both lists now block them too.
public enum EmailContentRuleList {
    public static let json = #"""
    [{"trigger":{"url-filter":".*","resource-type":["image","style-sheet","script","font","media","raw","svg-document","popup","ping"]},"action":{"type":"block"}},
     {"trigger":{"url-filter":".*","resource-type":["document"],"load-context":["child-frame"]},"action":{"type":"block"}}]
    """#

    /// For a message whose remote images the user allowed (GRE-188 §6.2): every block in `json` except
    /// `image`. The CSP still decides which images load, and a compile failure of either list leaves it enforcing.
    ///
    /// `svg-document` in this list means less than its name suggests, which the final security review
    /// measured rather than assumed. An EXTERNAL SVG used AS AN IMAGE does load under `remoteAllowed`:
    /// `mask="url(https://host/x.svg#m)"` and CSS `mask-image: url(https://host/x.svg)` both fetch, because
    /// WebKit classifies them as `image`, which is the destination this list stops blocking. It is not an
    /// escalation: an SVG fetched that way cannot chain further loads (an SVG referencing a second remote
    /// image and an `@import` was served, and neither fired), and external `filter`, `clip-path` and `<use>`
    /// never fetched at all. `svg-document` still blocks the standalone-document cases it is named for.
    ///
    /// The SECOND rule is GRE-467 item 2: cleartext images stay blocked even here. The CSP drops `http:`
    /// too, and the point of this file is that either guard alone is enough, so the rule has to exist in
    /// both or the pair is no longer independent.
    public static let exceptImagesJSON = #"""
    [{"trigger":{"url-filter":".*","resource-type":["style-sheet","script","font","media","raw","svg-document","popup","ping"]},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^http://","resource-type":["image"]},"action":{"type":"block"}},
     {"trigger":{"url-filter":".*","resource-type":["document"],"load-context":["child-frame"]},"action":{"type":"block"}}]
    """#

    /// The list for a policy. `json` stays the list for `embeddedOnly`: measured, it does not block `data:`
    /// images (spec §3), so embedded images need no exception in it.
    static func json(for policy: ImagePolicy) -> String {
        switch policy {
        case .embeddedOnly: return json
        case .remoteAllowed: return exceptImagesJSON
        }
    }

    /// The compiled list's identifier in the content rule list store, one per policy.
    static func identifier(for policy: ImagePolicy) -> String {
        switch policy {
        case .embeddedOnly: return "farnsworth-block-remote-2"
        // The identifier is bumped whenever the JSON changes. `WKContentRuleListStore` caches a COMPILED
        // list under its identifier, so reusing a name after editing the rules can leave a build
        // enforcing the previous list with no sign that it did (GRE-467 item 2 changed these rules, and
        // security review H1 added frames and `ping`: `-2`).
        case .remoteAllowed: return "farnsworth-block-remote-except-https-images-2"
        }
    }
}
