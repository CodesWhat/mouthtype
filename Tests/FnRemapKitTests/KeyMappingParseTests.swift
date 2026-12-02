import Foundation
import Testing

@testable import FnRemapKit

@Suite struct KeyMappingParseTests {
    @Test func aValidArrayParses() throws {
        let value: [[String: Any]] = [
            [FnRemapMapping.srcKey: NSNumber(value: 0xFF_0000_0003), FnRemapMapping.dstKey: NSNumber(value: 0x7_0000_006E)],
            [FnRemapMapping.srcKey: NSNumber(value: 1), FnRemapMapping.dstKey: NSNumber(value: 2)],
        ]
        let entries = try HIDKeyMappingStore.entries(from: value)
        #expect(entries.count == 2)
        #expect(entries[0] == FnRemapMapping.entry())
        #expect(entries[1] == [FnRemapMapping.srcKey: 1, FnRemapMapping.dstKey: 2])
    }

    @Test func anEmptyArrayParsesToNoEntries() throws {
        #expect(try HIDKeyMappingStore.entries(from: [[String: Any]]()).isEmpty)
    }

    @Test func aNonArrayValueIsUnsupported() {
        #expect(throws: KeyMappingError.unsupportedShape) { try HIDKeyMappingStore.entries(from: "nope") }
        #expect(throws: KeyMappingError.unsupportedShape) { try HIDKeyMappingStore.entries(from: NSNumber(value: 3)) }
        #expect(throws: KeyMappingError.unsupportedShape) { try HIDKeyMappingStore.entries(from: [FnRemapMapping.srcKey: 1]) }
    }

    @Test func aNonNumberValueIsUnsupported() {
        let value: [[String: Any]] = [[FnRemapMapping.srcKey: "text", FnRemapMapping.dstKey: NSNumber(value: 2)]]
        #expect(throws: KeyMappingError.unsupportedShape) { try HIDKeyMappingStore.entries(from: value) }
    }

    @Test func valuesAboveInt32KeepAll64Bits() throws {
        let big: Int64 = 0x7_0000_0039
        #expect(big > Int64(Int32.max))
        let value: [[String: Any]] = [[FnRemapMapping.srcKey: NSNumber(value: big), FnRemapMapping.dstKey: NSNumber(value: Int64.max)]]
        let entries = try HIDKeyMappingStore.entries(from: value)
        #expect(entries == [[FnRemapMapping.srcKey: big, FnRemapMapping.dstKey: Int64.max]])
    }
}
