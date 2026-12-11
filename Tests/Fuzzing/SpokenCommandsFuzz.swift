import Foundation

@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzSpokenCommands(_ data: UnsafePointer<UInt8>?, _ count: Int) -> Int32 {
    guard (0...4096).contains(count), count == 0 || data != nil else { return 0 }
    let text = String(decoding: UnsafeBufferPointer(start: data, count: count), as: UTF8.self)
    let chars = Array(text)
    let lower = TextScan.lowered(chars)
    let words = TextScan.words(chars, lower)

    let stage = SpokenCommands()
    let result = stage.apply(text)
    precondition(stage.apply(text) == result)

    // Only a whole word from the table can start a command, so text with none of them passes through untouched.
    let vocabulary = Set(SpokenCommandTable.entries.flatMap(\.words))
    if !words.contains(where: { vocabulary.contains($0.lower) }) {
        precondition(result.text == text)
        precondition(result.edits.isEmpty)
    }
    var position = 0
    for edit in result.edits {
        precondition(edit.stage == SpokenCommands.stageName)
        precondition(edit.position >= position && edit.position <= chars.count)
        position = edit.position
    }
    return 0
}
