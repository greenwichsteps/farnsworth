import Foundation

/// Links in a plain-text email: web addresses and email addresses found by Apple's data detector, made
/// into links the way another Mac mail app shows them (founder, 2026-12-05). Only the schemes an HTML email's
/// links may open (`EmailWebView.decide`), so a plain email cannot offer anything an HTML one cannot.
/// The text itself is never changed.
enum PlainTextLinks {
    static let allowedSchemes: Set<String> = ["http", "https", "mailto"]

    /// Where a detected address goes. One written with no scheme ("www.example.com") opens over https: the detector
    /// gives it http before macOS 27. One written as http stays http.
    static func destination(_ url: URL, written: some StringProtocol) -> URL {
        guard url.scheme?.lowercased() == "http", !written.lowercased().hasPrefix("http:"),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.scheme = "https"
        return parts.url ?? url
    }

    static func attributed(_ text: String) -> AttributedString {
        let key = text as NSString
        if let hit = cache.object(forKey: key) { return hit.value }
        var result = AttributedString(text)
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            for match in detector.matches(in: text, range: NSRange(location: 0, length: key.length)) {
                guard let url = match.url, let scheme = url.scheme?.lowercased(), allowedSchemes.contains(scheme),
                      let range = Range(match.range, in: text),
                      let lower = AttributedString.Index(range.lowerBound, within: result),
                      let upper = AttributedString.Index(range.upperBound, within: result) else { continue }
                result[lower..<upper].link = destination(url, written: text[range])
            }
        }
        cache.setObject(Box(result), forKey: key)
        return result
    }

    /// SwiftUI draws a message's body again on every update, and detection reads the whole text, so the
    /// result is kept per text rather than scanned each time.
    private final class Box { let value: AttributedString; init(_ v: AttributedString) { value = v } }
    nonisolated(unsafe) private static let cache: NSCache<NSString, Box> = {
        let c = NSCache<NSString, Box>(); c.countLimit = 64; return c
    }()
}
