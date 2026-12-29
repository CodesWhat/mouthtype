import AppKit
import MouthtypeTestSupport
import Testing

@testable import MouthtypeMac

@Suite(.serialized) @MainActor struct ScratchpadTests {
    private final class Focus {
        var active = true
        var key = true
    }

    private func pad(_ focus: Focus = Focus(), board: NSPasteboard = .withUniqueName()) -> ScratchpadModel {
        ScratchpadModel(
            pasteboard: board, defaults: TestDefaults.make("scratchpad"), isAppActive: { focus.active }, isKey: { _ in focus.key })
    }

    private func window(_ model: ScratchpadModel) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = model.scrollView
        window.makeFirstResponder(model.textView)
        return window
    }

    /// Undo groups close at the end of a run loop turn, as between two takes in the app.
    private func turn() { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01)) }

    @Test func wordsGoAtTheEndWithNormalSpacing() {
        let model = pad()
        #expect(model.insert("First."))
        #expect(model.insert("Second."))
        #expect(model.insert(", and more"))
        #expect(model.textView.string == "First. Second., and more")
        model.textView.string = "Line\n"
        #expect(model.insert("Next"))
        #expect(model.textView.string == "Line\nNext")
        #expect(model.insert("- item"))
        #expect(model.textView.string == "Line\nNext\n- item")
    }

    @Test func theSelectionStaysAndACursorAtTheEndFollows() {
        let model = pad()
        #expect(model.insert("one two"))
        #expect(model.textView.selectedRange() == NSRange(location: 7, length: 0))
        model.textView.setSelectedRange(NSRange(location: 0, length: 3))
        #expect(model.insert("three"))
        #expect(model.textView.string == "one two three")
        #expect(model.textView.selectedRange() == NSRange(location: 0, length: 3))
        model.textView.setSelectedRange(NSRange(location: 4, length: 0))
        #expect(model.insert("four"))
        #expect(model.textView.selectedRange() == NSRange(location: 4, length: 0))
        model.textView.setSelectedRange(NSRange(location: 14, length: 4))
        #expect(model.insert("five"))
        #expect(model.textView.selectedRange() == NSRange(location: 14, length: 4))
    }

    @Test func clearAsksNothingAndUndoBringsTheTextBack() {
        let model = pad()
        #expect(model.insert("Worth keeping."))
        turn()
        let before = model.generation
        model.clear()
        turn()
        #expect(model.textView.string.isEmpty && model.isEmpty && model.generation == before + 1)
        model.textView.undoManager?.undo()
        #expect(model.textView.string == "Worth keeping." && !model.isEmpty)
    }

    @Test func copyAllPutsTheWholeTextOnThePasteboardAndNothingWhenEmpty() {
        let board = NSPasteboard.withUniqueName()
        let model = pad(board: board)
        let untouched = board.changeCount
        model.copyAll()
        #expect(board.changeCount == untouched)
        #expect(model.insert("All of it."))
        model.textView.setSelectedRange(NSRange(location: 0, length: 3))
        model.copyAll()
        #expect(board.string(forType: .string) == "All of it.")
    }

    @Test func aRefusedEditSaysSo() {
        let model = pad()
        model.textView.isEditable = false
        #expect(!model.insert("No."))
        #expect(model.textView.string.isEmpty && model.isEmpty)
    }

    @Test func focusNeedsTheActiveAppItsKeyWindowTheEditorAndNoSheet() {
        let focus = Focus()
        let model = pad(focus)
        #expect(!model.hasFocus)
        let window = window(model)
        #expect(model.hasFocus)
        focus.key = false
        #expect(!model.hasFocus)
        focus.key = true
        focus.active = false
        #expect(!model.hasFocus)
        focus.active = true
        window.makeFirstResponder(nil)
        #expect(!model.hasFocus)
        model.focusEditor()
        #expect(model.hasFocus)
    }

    @Test func closingTheWindowKeepsTheTextAndRetiresTakesOnTheWay() {
        let model = pad()
        let window = ScratchpadWindow(model: model, shortcutName: { "Fn" })
        #expect(model.insert("Still here."))
        let before = model.generation
        window.window?.close()
        #expect(model.generation == before + 1 && model.textView.string == "Still here.")
        #expect(window.window?.title == "Scratchpad")
        #expect(window.window?.contentMinSize == ScratchpadView.minimumSize)
    }

    @Test func theMenuItemOpensIt() throws {
        var opened = 0
        let section = ScratchpadMenuSection { opened += 1 }
        let item = try #require(section.items.first)
        #expect(item.title == "Scratchpad")
        _ = item.target?.perform(item.action, with: item)
        #expect(opened == 1)
    }

    @Test(arguments: ["text", "take on the way"], [true, false])
    func quittingAsksWhenThePadWouldLoseSomething(what: String, quit: Bool) {
        let delegate = AppDelegate.forTesting()
        delegate.scratchpad = pad()
        var asked = 0
        delegate.confirmQuitWithScratchpad = {
            asked += 1
            return quit
        }
        delegate.replyToTermination = { _, _ in }
        if what == "text" { _ = delegate.scratchpad.insert("Unsaved.") } else { delegate.scratchpad.takeStarted("a") }
        #expect(delegate.applicationShouldTerminate(.shared) == (quit ? .terminateLater : .terminateCancel))
        #expect(asked == 1)
    }

    @Test func anEmptyPadAsksNothingAtQuit() {
        let delegate = AppDelegate.forTesting()
        delegate.scratchpad = pad()
        var asked = 0
        delegate.confirmQuitWithScratchpad = {
            asked += 1
            return false
        }
        delegate.replyToTermination = { _, _ in }
        #expect(delegate.applicationShouldTerminate(.shared) == .terminateLater)
        #expect(asked == 0)
    }

    @Test(arguments: ["text", "take on the way"])
    func anUpdateInstallWaitsForThePad(what: String) async {
        let delegate = AppDelegate.forTesting()
        delegate.scratchpad = pad()
        if what == "text" { _ = delegate.scratchpad.insert("Unsaved.") } else { delegate.scratchpad.takeStarted("a") }
        #expect(delegate.updateInstallHold == UpdateInstallHold(scratchpad: true))
        let updater = delegate.makeUpdater(driver: nil, phase: { .idle })
        var installed = 0
        updater.start()
        #expect(updater.postponeInstallation { installed += 1 })
        updater.refreshActivity()
        #expect(installed == 0)
        if what == "text" { delegate.scratchpad.clear() } else { delegate.scratchpad.takeEnded("a") }
        #expect(delegate.updateInstallHold == UpdateInstallHold())
        updater.refreshActivity()
        #expect(installed == 1)
    }

    @Test func theUpdateAdviceNamesThePadBesideTheFiles() {
        #expect(
            UpdateInstallHold(scratchpad: true).advice
                == "Copy what you need from the Scratchpad and clear it before the update installs.")
        #expect(
            UpdateInstallHold(waitingFiles: true, scratchpad: true).advice
                == "Finish or remove the waiting files before the update installs. Copy what you need from the Scratchpad and clear it before the update installs.")
        #expect(UpdateInstallHold().advice == nil)
    }
}
