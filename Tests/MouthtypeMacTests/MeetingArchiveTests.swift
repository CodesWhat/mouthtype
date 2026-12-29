import Foundation
import MouthtypeCore
import MouthtypeTestSupport
import Testing

@testable import MouthtypeMac

@Suite
struct MeetingArchiveTests {
    private let archive = AudioArchive(supportDirectory: TestScratch.folder("meeting-archive"))

    private func le32(_ data: Data, at offset: Int) -> Int {
        data[offset..<offset + 4].reversed().reduce(0) { $0 << 8 | Int($1) }
    }

    private func putPartial(_ data: Data, id: String) throws {
        try FileManager.default.createDirectory(at: archive.directory, withIntermediateDirectories: true)
        try data.write(to: archive.partialURL(for: id))
    }

    @Test func finishingATruncatedPartialWritesItsTrueSizes() async throws {
        try archive.appendPartial(samples: [Float](repeating: 0.25, count: 1_600), id: "cut")
        let partial = archive.partialURL(for: "cut")
        let whole = try Data(contentsOf: partial)
        #expect(le32(whole, at: 40) == Int(UInt32.max))
        // Cut short in the middle of a sample.
        try whole.dropLast(201).write(to: partial)

        let entry = try #require(try archive.finishPartial(id: "cut"))

        #expect(entry.url == archive.url(for: "cut"))
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        let data = try Data(contentsOf: entry.url)
        #expect(data.count == 44 + 2_998)
        #expect(entry.byteSize == data.count)
        #expect(le32(data, at: 4) == 36 + 2_998)
        #expect(le32(data, at: 40) == 2_998)
        let decoded = try await MacAudioFileDecoder().decode(entry.url, limits: .standard)
        #expect(decoded.samples.count == 1_499)
    }

    @Test(arguments: [0, 20, 43, 44, 45])
    func finishingAnEmptyPartialRemovesIt(_ length: Int) throws {
        try archive.appendPartial(samples: [0.5], id: "empty")
        let partial = archive.partialURL(for: "empty")
        try Data(contentsOf: partial).prefix(length).write(to: partial)

        #expect(try archive.finishPartial(id: "empty") == nil)
        #expect(archive.listedFileNames() == [])
    }

    @Test func finishingAMissingPartialIsNil() throws {
        #expect(try archive.finishPartial(id: "nobody") == nil)
        #expect(!FileManager.default.fileExists(atPath: archive.directory.path))
    }

    @Test(arguments: [Data(repeating: 7, count: 44), Data(repeating: 7, count: 100)])
    func aFileThatIsNotOursIsLeftAlone(_ data: Data) throws {
        try putPartial(data, id: "other")
        #expect(throws: AudioArchive.ArchiveError.notWav) { try archive.finishPartial(id: "other") }
        #expect(try Data(contentsOf: archive.partialURL(for: "other")) == data)
    }

    @Test func neverReplacesAFinishedRecording() throws {
        try archive.write(samples: [0.5, 0.5], id: "taken")
        try archive.appendPartial(samples: [0.25], id: "taken")

        #expect(throws: (any Error).self) { try archive.finishPartial(id: "taken") }
        #expect(try archive.read(id: "taken").count == 2)
        #expect(try AudioArchive.read(contentsOf: archive.partialURL(for: "taken")).count == 1)
    }

    @Test func listsLeftoversAndNotFinishedRecordings() throws {
        #expect(try archive.partialIDs() == [])
        try archive.appendPartial(samples: [0.5], id: "b")
        try archive.appendPartial(samples: [0.5], id: "a")
        try archive.write(samples: [0.5], id: "done")
        #expect(try archive.partialIDs() == ["a", "b"])

        try archive.finishPartial(id: "a")
        #expect(try archive.partialIDs() == ["b"])
    }
}
