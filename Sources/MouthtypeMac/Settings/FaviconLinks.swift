import Foundation

/// Finds icon links in a page's HTML and ranks them. Pure, so it is tested without a network.
enum FaviconLinks {
    private static let targetSize = 64

    /// Candidate icon URLs for `base`, best first: sizes nearest 64px lead, a scalable icon counts as 64, and an icon with no declared size
    /// counts as 32. Only https links on the site's own host (or a subdomain of it) are kept.
    static func candidates(html: String, base: URL) -> [URL] {
        guard let baseHost = base.host?.lowercased() else { return [] }
        var ranked: [(url: URL, score: Int, order: Int)] = []
        var seen = Set<String>()
        for (order, tag) in linkTags(in: html).enumerated() {
            let attributes = parseAttributes(tag)
            let rel = Set((attributes["rel"] ?? "").lowercased().split(whereSeparator: \.isWhitespace).map(String.init))
            guard rel.contains("icon") || rel.contains("apple-touch-icon") || rel.contains("apple-touch-icon-precomposed") else { continue }
            guard let href = attributes["href"]?.trimmingCharacters(in: .whitespacesAndNewlines), !href.isEmpty,
                let url = URL(string: href, relativeTo: base)?.absoluteURL,
                url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), isHostOrSubdomain(host, of: baseHost),
                seen.insert(url.absoluteString).inserted
            else { continue }
            ranked.append((url, score(sizes: attributes["sizes"], type: attributes["type"], path: url.path), order))
        }
        return ranked.sorted { ($0.score, $0.order) < ($1.score, $1.order) }.map(\.url)
    }

    /// True when `host` is `base` or a subdomain of it. Exact labels only, so `a.co.uk` and `b.co.uk` are different sites. A leading `www.`
    /// on `base` is ignored, since `www.example.com` and `example.com` are the same site.
    static func isHostOrSubdomain(_ host: String, of base: String) -> Bool {
        let host = host.lowercased()
        var base = base.lowercased()
        if base.hasPrefix("www.") { base.removeFirst(4) }
        return host == base || host.hasSuffix("." + base)
    }

    private static func score(sizes: String?, type: String?, path: String) -> Int {
        let tokens = (sizes ?? "").lowercased().split(whereSeparator: \.isWhitespace)
        if tokens.contains("any") || type?.lowercased() == "image/svg+xml" || path.lowercased().hasSuffix(".svg") { return 0 }
        let dimensions = tokens.compactMap { token -> Int? in
            let parts = token.split(separator: "x")
            guard parts.count == 2, let width = declaredDimension(parts[0]), let height = declaredDimension(parts[1]) else { return nil }
            return min(width, height)
        }
        guard !dimensions.isEmpty else { return abs(32 - targetSize) }
        return dimensions.map { abs($0 - targetSize) }.min() ?? 0
    }

    /// A site-declared pixel size: digits only (no sign) and within 1...4096, so the arithmetic on it cannot overflow.
    private static func declaredDimension(_ text: Substring) -> Int? {
        guard text.first?.isASCII == true, text.first?.isNumber == true, let value = Int(text), (1...4096).contains(value) else { return nil }
        return value
    }

    private static func linkTags(in html: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: "<link\\b[^>]*>", options: [.caseInsensitive]) else { return [] }
        let range = NSRange(html.startIndex..., in: html)
        return regex.matches(in: html, range: range).compactMap { Range($0.range, in: html).map { String(html[$0]) } }
    }

    private static func parseAttributes(_ tag: String) -> [String: String] {
        guard let regex = try? NSRegularExpression(pattern: "([a-zA-Z_:-]+)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'>]+))") else { return [:] }
        var result: [String: String] = [:]
        let range = NSRange(tag.startIndex..., in: tag)
        for match in regex.matches(in: tag, range: range) {
            guard let nameRange = Range(match.range(at: 1), in: tag) else { continue }
            let value = (2...4).compactMap { Range(match.range(at: $0), in: tag).map { String(tag[$0]) } }.first ?? ""
            let name = tag[nameRange].lowercased()
            if result[name] == nil { result[name] = value }
        }
        return result
    }
}
