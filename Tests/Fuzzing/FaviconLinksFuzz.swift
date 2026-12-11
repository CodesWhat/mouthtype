import Foundation

@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzFaviconLinks(_ data: UnsafePointer<UInt8>?, _ count: Int) -> Int32 {
    guard (0...4096).contains(count), count == 0 || data != nil else { return 0 }
    let input = String(decoding: UnsafeBufferPointer(start: data, count: count), as: UTF8.self)
    let base = URL(string: "https://www.example.com/page")!
    let parts = input.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
    // The first line is a `sizes` value and the second an href, placed in a well-formed tag. The whole input is also
    // parsed as raw HTML, so the tag scanner and attribute parser see arbitrary markup.
    let sizes = parts.first ?? ""
    let href = parts.count > 1 ? parts[1] : "/icon.png"
    let tag = "<link rel=\"icon\" sizes=\"\(sizes)\" href=\"\(href)\">"
    for html in [tag, input] {
        let urls = FaviconLinks.candidates(html: html, base: base)
        var seen = Set<String>()
        for url in urls {
            precondition(url.scheme?.lowercased() == "https")
            precondition(FaviconLinks.isHostOrSubdomain(url.host?.lowercased() ?? "", of: "www.example.com"))
            precondition(seen.insert(url.absoluteString).inserted)
        }
    }
    return 0
}
