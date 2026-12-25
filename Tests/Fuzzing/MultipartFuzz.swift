import Foundation

private struct Outcome: Equatable {
    var events: [MultipartEvent] = []
    var refusal: String?
}

private func read(_ bytes: [UInt8], in step: Int) -> Outcome {
    var parser = MultipartParser(boundary: "XyZ")
    var outcome = Outcome()
    do {
        var start = 0
        while start < bytes.count {
            let end = min(start + step, bytes.count)
            try parser.append(Data(bytes[start..<end])) { event in
                // Where a part's content is cut depends on the chunks, so it's compared joined up.
                if case .data(let next) = event, case .data(let last) = outcome.events.last {
                    outcome.events[outcome.events.count - 1] = .data(last + next)
                } else {
                    outcome.events.append(event)
                }
            }
            // A part's headers, and a blank line part way in, are the most that is ever kept back.
            precondition(parser.heldBytes <= MultipartParser.maximumHeaderBytes + 3)
            start = end
        }
        try parser.finish()
    } catch let failure as MultipartParser.Failure {
        outcome.refusal = failure.message
    } catch {
        preconditionFailure()
    }
    return outcome
}

@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzMultipart(_ data: UnsafePointer<UInt8>?, _ count: Int) -> Int32 {
    guard (2...4096).contains(count), let data else { return 0 }
    let input = UnsafeBufferPointer(start: data, count: count)
    // The first byte picks the chunk size. The second repeats the rest, so the header and part limits are within reach.
    let step = 1 + Int(input[0])
    let bytes = Array([[UInt8]](repeating: Array(input.dropFirst(2)), count: 1 + Int(input[1] % 8)).joined())
    var whole = read(bytes, in: max(1, bytes.count))
    var split = read(bytes, in: step)
    // A refusal partway through content may come after more or less of that content was passed on.
    if whole.refusal != nil {
        if case .data = whole.events.last { whole.events.removeLast() }
        if case .data = split.events.last { split.events.removeLast() }
    }
    precondition(whole == split)
    let parts = whole.events.filter { if case .begin = $0 { true } else { false } }
    precondition(parts.count <= MultipartParser.maximumParts)

    // The same bytes as a `Content-Type` value.
    let text = String(decoding: input.dropFirst(2), as: UTF8.self)
    if let boundary = MultipartParser.boundary(contentType: text) { precondition((1...70).contains(boundary.utf8.count)) }
    if let header = HeaderParameters(text) { precondition(header.quoted.isSubset(of: header.parameters.keys)) }
    return 0
}
