import Foundation

@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzAutomationURL(_ data: UnsafePointer<UInt8>?, _ count: Int) -> Int32 {
    guard (0...2048).contains(count), count == 0 || data != nil else { return 0 }
    let input = String(decoding: UnsafeBufferPointer(start: data, count: count), as: UTF8.self)
    // Try the bytes as a whole URL and as the part after the scheme, so mutations reach the verb and query parsing.
    for candidate in [input, "mouthtype://" + input] {
        guard let url = URL(string: candidate) else { continue }
        switch AutomationURL.parse(url) {
        case .success(let command):
            precondition(url.scheme?.lowercased() == AutomationURL.scheme)
            precondition(AutomationCommand.verbs.contains(command.verb))
            precondition(!command.verb.isEmpty)
            if case .open(let page) = command { precondition(AutomationPage(rawValue: page.rawValue) == page) }
            // The verb alone, as documented, must parse back to the same command.
            if case .open = command { break }
            let canonical = URL(string: "mouthtype://" + command.verb)!
            precondition(AutomationURL.parse(canonical) == .success(command))
        case .failure(let error):
            if case .unknownVerb(let verb) = error { precondition(!AutomationCommand.verbs.contains(verb)) }
            if case .unknownPage(let page) = error { precondition(AutomationPage(rawValue: page) == nil) }
        }
    }
    return 0
}
