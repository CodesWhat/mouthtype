import Foundation

@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzWebsiteContext(_ data: UnsafePointer<UInt8>?, _ count: Int) -> Int32 {
    guard (0...2048).contains(count), count == 0 || data != nil else { return 0 }
    let input = String(decoding: UnsafeBufferPointer(start: data, count: count), as: UTF8.self)
    let bundles = ["com.apple.Safari", "com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser"]
    let documents = [input, "https://" + input, "http://" + input]
    for document in documents {
        let host = WebsiteContext.host(document: document, bundleID: bundles[count % bundles.count])
        if let host {
            // A stored domain is already normalized, has no scheme, port, credentials or path, and matches itself.
            precondition(DomainName.normalized(host) == host)
            precondition(host == host.lowercased())
            precondition(host.split(separator: ".").count >= 2)
            precondition(!host.contains("/") && !host.contains("@") && !host.contains(":"))
        }
        precondition(WebsiteContext.host(document: document, bundleID: "com.example.NotABrowser") == nil)
        precondition(WebsiteContext.host(document: document, bundleID: nil) == nil)
    }
    if let domain = DomainName.normalized(input) { precondition(DomainName.normalized(domain) == domain) }
    return 0
}
