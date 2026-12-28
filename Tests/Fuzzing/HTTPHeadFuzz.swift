import Foundation

private enum Outcome: Equatable {
    case waiting
    case head(HTTPRequestHead, rest: Data)
    case refused(HTTPParseError)
}

private func read(_ bytes: [UInt8], in step: Int) -> Outcome {
    var parser = HTTPHeadParser()
    var start = 0
    while start < bytes.count {
        let end = min(start + step, bytes.count)
        do {
            if let parsed = try parser.append(bytes[start..<end]) {
                return .head(parsed.head, rest: parsed.rest + Data(bytes[end...]))
            }
        } catch let error as HTTPParseError {
            return .refused(error)
        } catch {
            preconditionFailure()
        }
        // Waiting for more never keeps more than a whole head.
        precondition(parser.heldBytes <= HTTPHeadParser.maximumBytes)
        start = end
    }
    return .waiting
}

@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzHTTPHead(_ data: UnsafePointer<UInt8>?, _ count: Int) -> Int32 {
    guard (2...4096).contains(count), let data else { return 0 }
    let input = UnsafeBufferPointer(start: data, count: count)
    // The first byte picks the chunk size. The second repeats the rest, so the size limit is within reach.
    let step = 1 + Int(input[0])
    let bytes = Array([[UInt8]](repeating: Array(input.dropFirst(2)), count: 1 + Int(input[1] % 8)).joined())
    let whole = read(bytes, in: max(1, bytes.count))
    precondition(read(bytes, in: step) == whole)
    if case .head(let head, let rest) = whole {
        precondition(head.contentLength.map { $0 >= 0 && !head.chunked } ?? true)
        precondition(head.path.hasPrefix("/") && !head.path.contains("?"))
        precondition(rest.count < bytes.count)
    }
    return 0
}
