import AppKit
import MouthtypeCore
import Observation

/// The Scratchpad's text, held for as long as the app runs and never written to disk. It owns the editor, so the text and
/// its undo history outlive the window.
@MainActor @Observable final class ScratchpadModel: NSObject, NSTextViewDelegate, @preconcurrency NSTextStorageDelegate, ScratchpadReceiving {
    private(set) var isEmpty = true
    /// Takes on their way here, which a quit or an update would lose as surely as the text.
    private(set) var pendingTakes: Set<String> = []
    private(set) var easyReader = false
    @ObservationIgnored private(set) var generation = 0

    @ObservationIgnored let scrollView: NSScrollView
    @ObservationIgnored let textView: NSTextView
    @ObservationIgnored private let history = UndoManager()
    @ObservationIgnored private let pasteboard: NSPasteboard
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let isAppActive: @MainActor () -> Bool
    @ObservationIgnored private let isKey: @MainActor (NSWindow) -> Bool

    init(
        pasteboard: NSPasteboard = .general, defaults: UserDefaults = .standard,
        isAppActive: @escaping @MainActor () -> Bool = { NSApp?.isActive == true },
        isKey: @escaping @MainActor (NSWindow) -> Bool = { $0.isKeyWindow }
    ) {
        self.pasteboard = pasteboard
        self.defaults = defaults
        self.isAppActive = isAppActive
        self.isKey = isKey
        scrollView = NSTextView.scrollableTextView()
        textView = scrollView.documentView as! NSTextView
        super.init()
        textView.delegate = self
        textView.textStorage?.delegate = self
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 12, height: 4)
        textView.insertionPointColor = DesignPalette.NS.ink
        textView.setAccessibilityLabel("Scratchpad text")
        textView.setAccessibilityIdentifier("scratchpad-editor")
        scrollView.drawsBackground = false
        scrollView.autohidesScrollers = true
        refreshReading()
    }

    var hasFocus: Bool {
        guard let window = textView.window else { return false }
        return isAppActive() && isKey(window) && window.attachedSheet == nil && window.firstResponder === textView
    }

    /// The end of the pad, where a take goes.
    var context: InsertionContext? { InsertionContext(before: String(textView.string.suffix(200))) }

    /// Whether quitting would lose something.
    var holdsSomething: Bool { !isEmpty || !pendingTakes.isEmpty }

    func takeStarted(_ id: String) { pendingTakes.insert(id) }

    func takeEnded(_ id: String) {
        if pendingTakes.contains(id) { pendingTakes.remove(id) }
    }

    /// Adds `text` at the end. The selection stays where it is, except a cursor at the end, which follows the new words.
    func insert(_ text: String) -> Bool {
        let end = textView.string.utf16.count
        let selection = textView.selectedRange()
        let before = textView.string.last.map(TextBeforeCursor.character) ?? .start
        guard replace(NSRange(location: end, length: 0), with: Spacing.spaced(text, before: before)) else { return false }
        let followed = selection == NSRange(location: end, length: 0)
        textView.setSelectedRange(followed ? NSRange(location: textView.string.utf16.count, length: 0) : selection)
        if followed { textView.scrollRangeToVisible(textView.selectedRange()) }
        return true
    }

    func clear() {
        generation += 1
        if !isEmpty { _ = replace(NSRange(location: 0, length: textView.string.utf16.count), with: "") }
        focusEditor()
    }

    func closed() { generation += 1 }

    func copyAll() {
        guard !isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(textView.string, forType: .string)
        focusEditor()
    }

    /// A click on one of the pad's buttons must not leave the next take with nowhere to go.
    func focusEditor() { textView.window?.makeFirstResponder(textView) }

    func refreshReading() {
        easyReader = defaults.bool(forKey: SettingsModel.easyReaderKey)
        let size = DesignReading(enlarged: easyReader).body
        let font = NSFont(name: FontRegistry.sansNames[0], size: size) ?? .systemFont(ofSize: size)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: DesignPalette.NS.ink, .paragraphStyle: paragraph,
        ]
        textView.textStorage?.setAttributes(attributes, range: NSRange(location: 0, length: textView.string.utf16.count))
        textView.typingAttributes = attributes
    }

    /// Every change to the text, an Undo's included, which doesn't always reach the text view's delegate.
    func textStorage(
        _ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions, range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        if isEmpty != (textStorage.length == 0) { isEmpty = textStorage.length == 0 }
    }

    func undoManager(for view: NSTextView) -> UndoManager? { history }

    /// An edit of our own, made the way typing is so Undo takes it back. False when AppKit refuses it.
    private func replace(_ range: NSRange, with text: String) -> Bool {
        textView.breakUndoCoalescing()
        guard textView.isEditable, let storage = textView.textStorage,
            textView.shouldChangeText(in: range, replacementString: text)
        else { return false }
        storage.replaceCharacters(in: range, with: NSAttributedString(string: text, attributes: textView.typingAttributes))
        textView.didChangeText()
        return true
    }
}
