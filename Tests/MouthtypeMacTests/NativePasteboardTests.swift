import AppKit
import Testing
@testable import MouthtypeMac

@MainActor @Suite struct NativePasteboardTests {
    private final class NoKeyboardEvents: PasteEventPosting {
        var posts = 0
        func postPaste(keyCode: CGKeyCode, targetPID: pid_t?) -> Bool { posts += 1; return true }
    }

    private func seed(_ board: NSPasteboard) throws {
        let rich = NSPasteboardItem()
        rich.setString("Clipboard formatting stays mine.", forType: .string)
        rich.setData(Data("{\\rtf1\\ansi\\b Clipboard formatting stays mine.\\b0}".utf8), forType: .rtf)
        rich.setData(Data("<b>Clipboard formatting stays mine.</b>".utf8), forType: .html)
        let second = NSPasteboardItem()
        second.setData(Data([0, 1, 255, 0, 42]), forType: .init("app.mouthtype.qa-bytes"))
        try #require(board.writeObjects([rich, second]))
    }

    @Test func richItemsSurviveARealPromiseReadAndScheduledRestoration() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try seed(board)
        let access = SystemPasteboard(board)
        let original = access.snapshot()
        let poster = NoKeyboardEvents()
        var scheduled: [@MainActor () -> Void] = []
        let session = PasteboardSession(pasteboard: access, poster: poster, schedule: { _, work in scheduled.append(work) }, boundedSnapshotsOnly: false)

        #expect(session.paste("First take", keyCode: 9, targetPID: nil))
        #expect(board.string(forType: .string) == "First take")
        #expect(session.readCount == 1)
        await Task.yield()
        while !scheduled.isEmpty { scheduled.removeFirst()() }
        #expect(!session.isRestorePending)
        #expect(access.snapshot() == original)
        #expect(original.items.count == 2)
        let formats = Set(original.items[0].map(\.type))
        #expect(
            formats.isSuperset(of: [
                NSPasteboard.PasteboardType.string.rawValue,
                NSPasteboard.PasteboardType.rtf.rawValue, NSPasteboard.PasteboardType.html.rawValue,
            ]))
        #expect(poster.posts == 1)
    }

    @Test func theBoundedReadReturnsTheSameBytesAsTheDirectOneAndRoundTripsThem() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try seed(board)
        let access = SystemPasteboard(board)
        let direct = access.snapshot()
        let outcome = await access.snapshot(limits: .standard)
        #expect(outcome == .snapshot(direct))
        var scheduled: [@MainActor () -> Void] = []
        let session = PasteboardSession(pasteboard: access, poster: NoKeyboardEvents(), schedule: { _, work in scheduled.append(work) })
        #expect(await session.prepareForPaste() == .waited)
        #expect(session.paste("First take", keyCode: 9, targetPID: nil))
        await Task.yield()
        while !scheduled.isEmpty { scheduled.removeFirst()() }
        #expect(access.snapshot() == direct)
        let binary = try #require(direct.items.last?.first)
        #expect(binary.data == Data([0, 1, 255, 0, 42]))
    }

    @Test func aClipboardOverTheByteLimitIsLeftExactlyAsItWas() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try seed(board)
        let access = SystemPasteboard(board)
        let before = access.snapshot(), count = board.changeCount
        #expect(await access.snapshot(limits: PasteboardSnapshotLimits(budget: 5, maxBytes: 16)) == .tooLarge)
        let session = PasteboardSession(
            pasteboard: access, poster: NoKeyboardEvents(), schedule: { _, _ in },
            snapshotLimits: PasteboardSnapshotLimits(budget: 5, maxBytes: 16))
        #expect(await session.prepareForPaste() == .unavailable("The clipboard holds too much to save and put back"))
        #expect(board.changeCount == count && access.snapshot() == before && !session.isRestorePending)
    }

    @Test func aCopyMadeAfterTheBoundedReadStartedIsNotReplacedByAStaleSave() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try seed(board)
        let access = SystemPasteboard(board)
        let session = PasteboardSession(pasteboard: access, poster: NoKeyboardEvents(), schedule: { _, _ in })
        let preparing = Task { await session.prepareForPaste() }
        board.clearContents()
        try #require(board.setString("A newer copy", forType: .string))
        let outcome = await preparing.value
        // The read either began before the copy and is refused as stale, or after it and saved the newer copy: never the old one.
        if outcome == .waited {
            #expect(session.paste("Take", keyCode: 9, targetPID: nil))
            session.restoreForTermination()
        }
        #expect(board.string(forType: .string) == "A newer copy")
    }

    @Test func aNewNativeCopyWinsOverPendingAndShutdownRestores() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try seed(board)
        let access = SystemPasteboard(board)
        var scheduled: [@MainActor () -> Void] = []
        let session = PasteboardSession(pasteboard: access, poster: NoKeyboardEvents(), schedule: { _, work in scheduled.append(work) }, boundedSnapshotsOnly: false)
        #expect(session.paste("Pending take", keyCode: 9, targetPID: nil))
        board.clearContents()
        try #require(board.setString("A newer copy", forType: .string))
        session.restoreForTermination()
        while !scheduled.isEmpty { scheduled.removeFirst()() }
        #expect(board.string(forType: .string) == "A newer copy")
        #expect(!session.isRestorePending)
    }
}
