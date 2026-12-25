import AppKit
import MouthtypeTestSupport
import Testing

@testable import MouthtypeCore
@testable import MouthtypeMac

private let listed = "test.formatted"
private let markdown = "Send the **draft** to [Sam](https://a.example/?q=1&r=2)"
private let rendered = "Send the draft to Sam"
private let richTypes: [NSPasteboard.PasteboardType] = [.html, .rtf, .string]

@MainActor
private final class Poster: PasteEventPosting {
    var posts = 0
    var returns = 0
    var typed = ""
    var onPost: (() -> Void)?
    func postPaste(keyCode: CGKeyCode, targetPID: pid_t?) -> Bool {
        posts += 1
        onPost?()
        return true
    }
    func postReturn(chord: SendChord, targetPID: pid_t?) -> Bool {
        returns += 1
        return true
    }
    func postText(_ text: String, targetPID: pid_t?) -> Bool {
        typed += text
        return true
    }
    func postShiftReturn(targetPID: pid_t?) -> Bool {
        typed += "\n"
        return true
    }
}

@MainActor
private final class Keys: PasteKeyResolving {
    func pasteKeyCode() -> CGKeyCode? { 9 }
}

@MainActor
private final class Field: FocusReading {
    var current: FocusSnapshot
    var before: TextBeforeCursor = .unknown
    var isSecureInputEnabled = false
    var style: PasteStyle?
    var styleReads = 0
    var onStyleRead: (() -> Void)?
    var styleLength: Int?
    var styleLatin: Bool?
    func pasteStyle(of element: FocusedElement, length: Int?, latin: Bool) -> PasteStyle? {
        styleLength = length
        styleLatin = latin
        styleReads += 1
        onStyleRead?()
        return style
    }
    /// What the field holds now; nil reads as unreadable.
    var read: () -> FieldReading = { FieldReading() }
    init(bundleID: String) {
        current = FocusSnapshot(
            pid: 100, bundleID: bundleID, appName: "Example", role: "AXTextArea", element: FocusedElement(AXUIElementCreateApplication(100)))
    }
    func snapshot() -> FocusSnapshot { current }
    func textBeforeCursor(of element: FocusedElement) -> TextBeforeCursor { before }
    func readField(of element: FocusedElement) -> FieldReading { read() }

    /// A field holding `text` with the caret at its end.
    static func holding(_ text: String) -> FieldReading {
        let length = (text as NSString).length
        return FieldReading(value: text, length: length, selection: NSRange(location: length, length: 0))
    }
}

/// A delivery over the real pasteboard code on a private pasteboard, with a hand-run restore schedule.
@MainActor
private final class Rig {
    let board = NSPasteboard.withUniqueName()
    let poster = Poster()
    let field: Field
    var scheduled: [@MainActor () -> Void] = []
    var inserter: TextInserter!

    init(
        bundleID: String = listed, formats: Set<String> = [listed], types: Set<String> = [], chunks: Bool = false,
        sends: Bool = false
    ) {
        field = Field(bundleID: bundleID)
        // Frozen, so a busy main actor can't make a read-back late.
        let instant = ContinuousClock.now
        inserter = TextInserter(
            focus: field, pasteboard: SystemPasteboard(board), poster: poster, keys: Keys(),
            schedule: { [unowned self] _, work in scheduled.append(work) }, now: { instant }, chunkedPaste: { _ in chunks },
            sendsReturn: { _ in sends }, typesInsteadOfPaste: { types.contains($0) }, formatsPaste: { formats.contains($0) },
            isTrusted: { true })
    }

    func seed() throws {
        let item = NSPasteboardItem()
        item.setString("Clipboard formatting stays mine.", forType: .string)
        item.setData(Data("{\\rtf1\\ansi\\b mine\\b0}".utf8), forType: .rtf)
        item.setData(Data("<b>mine</b>".utf8), forType: .html)
        board.clearContents()
        try #require(board.writeObjects([item]))
    }

    /// The pasted item's types, and what a target reading each gets.
    func contents() -> [String: Data] {
        var out: [String: Data] = [:]
        for type in board.pasteboardItems?.first?.types ?? [] { out[type.rawValue] = board.data(forType: type) }
        return out
    }

    func restore() async {
        // A read's receipt hops to the main actor first.
        for _ in 0..<5 { await Task.yield() }
        while !scheduled.isEmpty { scheduled.removeFirst()() }
    }

    isolated deinit { board.releaseGlobally() }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct FormattedPasteTests {
    // MARK: Formats

    private func formats(_ text: String, before: TextBeforeCursor = .unknown) throws -> FormattedPaste {
        try #require(FormattedPaste.make(original: text, before: before))
    }

    private func imported(_ paste: FormattedPaste) throws -> NSAttributedString {
        try #require(NSAttributedString(rtf: Data(paste.rtf.utf8), documentAttributes: nil))
    }

    @Test func textWithNoSupportedMarkdownMakesNoFormats() {
        #expect(FormattedPaste.make(original: "2 * 3 * 4", before: .character("o")) == nil)
    }

    @Test func htmlCarriesStructureAndEscapesEverything() throws {
        let paste = try formats("**<script>&\"** and `<img src=x>` [a<b](https://a.example/?q=1&r=2)")
        #expect(
            paste.html
                == "<meta charset=\"utf-8\"><strong>&lt;script&gt;&amp;&quot;</strong> and <code>&lt;img src=x&gt;</code> "
                + "<a href=\"https://a.example/?q=1&amp;r=2\">a&lt;b</a>")
        for banned in ["<script", "<img", "<style", "style=", "font", "color", "size="] { #expect(!paste.html.contains(banned), "\(banned)") }
    }

    @Test func htmlBlocksAndLineBreaksFollowTheLines() throws {
        #expect(
            try formats("# T\nintro  **a**\nnext\n\nlast\n- one\n  - two\n- three\n\n3. c\n4. d\n1. e\n2. f\nend").html
                == "<meta charset=\"utf-8\"><h1>T</h1>intro &nbsp;<strong>a</strong><br>next<br><br>last"
                + "<ul><li>one<ul><li>two</li></ul></li><li>three</li></ul><br><ol start=\"3\"><li>c</li><li>d</li></ol>"
                + "<ol><li>e</li><li>f</li></ol>end")
    }

    @Test func noFontsSizesOrColoursAreWrittenIntoRTF() throws {
        let rtf = try formats("# T\n**a** *b* `c` [d](https://a.example)\n- e\n- f").rtf
        for banned in ["\\fonttbl", "\\f0", "\\fs", "\\cf", "\\colortbl"] { #expect(!rtf.contains(banned), "\(banned)") }
    }

    @Test func rtfReadsBackAsTheSameWordsWithTheirFormatting() throws {
        let paste = try formats("# Title\n**bold** and *italic* é 🎉 שלום {x} \\y [link](https://a.example)")
        let text = try imported(paste)
        #expect(text.string == paste.plain)
        func traits(_ word: String) -> NSFontDescriptor.SymbolicTraits {
            let at = (text.string as NSString).range(of: word).location
            return (text.attribute(.font, at: at, effectiveRange: nil) as? NSFont)?.fontDescriptor.symbolicTraits ?? []
        }
        #expect(traits("Title").contains(.bold))
        #expect(traits("bold").contains(.bold) && !traits("bold").contains(.italic))
        #expect(traits("italic").contains(.italic) && !traits("italic").contains(.bold))
        #expect(!traits("and").contains(.bold))
        let at = (text.string as NSString).range(of: "link").location
        #expect((text.attribute(.link, at: at, effectiveRange: nil) as? URL)?.absoluteString == "https://a.example")
    }

    @Test func rtfListsAreRealListsThatDrawTheirOwnMarkers() throws {
        let paste = try formats("- one\n  - two\n3. three\n4. four\nafter")
        #expect(paste.plain == "• one\n  • two\n3. three\n4. four\nafter")
        let text = try imported(paste)
        #expect(text.string == paste.unmarked?.replacingOccurrences(of: "  ", with: ""))
        func lists(_ word: String) -> [String] {
            let at = (text.string as NSString).range(of: word).location
            let style = text.attribute(.paragraphStyle, at: at, effectiveRange: nil) as? NSParagraphStyle
            return style?.textLists.map(\.markerFormat.rawValue) ?? []
        }
        #expect(lists("one") == ["{disc}"])
        #expect(lists("two").count == 2)
        #expect(lists("three") == ["{decimal}."])
        #expect(lists("after").isEmpty)
    }

    @Test(arguments: [
        "https://a.example/café?q=ü", "https://bücher.example/a", "https://a.example/caf%C3%A9", "mailto:jürgen@例え.jp",
    ])
    func htmlAndRTFCarryTheSameWholeAddress(address: String) throws {
        let encoded = try #require(MarkdownDocument.read("[x](\(address))")?.lines.first?.spans.first?.link)
        let paste = try formats("[x](\(address))")
        #expect(paste.html == "<meta charset=\"utf-8\"><a href=\"\(encoded)\">x</a>")
        let link = try imported(paste).attribute(.link, at: 0, effectiveRange: nil)
        #expect((link as? URL)?.absoluteString == encoded)
    }

    /// The space is decided from what lands in the field: "**重要**" needs none after a letter, because "重要" needs none.
    @Test(arguments: [("**重要**", "重要"), ("**สำคัญ**", "สำคัญ")])
    func spacingFollowsTheRenderedWords(text: String, words: String) async {
        let rig = Rig()
        rig.field.before = .character("o")
        let result = await rig.inserter.deliver(text, startFocus: nil)
        #expect(rig.board.string(forType: .string) == words && result.fieldText == words)
        #expect(rig.board.data(forType: .html)?.starts(with: Data("<meta charset=\"utf-8\"><strong>".utf8)) == true)
        // History and Copy keep what they would have had for a plain paste.
        #expect(result.finalText == " " + text)
    }

    @Test func aNumberedListIsMarkedSoItIsNotWatched() async {
        let numbered = Rig()
        #expect(await numbered.inserter.deliver("1. jon\n2. sam", startFocus: nil).fieldMayDropNumbers)
        let bulleted = Rig()
        #expect(await bulleted.inserter.deliver("- jon\n- **sam**", startFocus: nil).fieldMayDropNumbers == false)
        let unlisted = Rig(bundleID: "test.other")
        #expect(await unlisted.inserter.deliver("1. jon\n2. sam", startFocus: nil).fieldMayDropNumbers == false)
    }

    @Test func theSpaceOrNewLineFromSpacingSurvivesInEveryFormat() throws {
        let spaced = try formats("**a**", before: .character("o"))
        #expect(spaced.plain == " a")
        #expect(spaced.html == "<meta charset=\"utf-8\">&nbsp;<strong>a</strong>")
        #expect(try imported(spaced).string == " a")
        let broken = try formats("- a\n- b", before: .character("o"))
        #expect(broken.plain == "\n• a\n• b" && broken.unmarked == "\na\nb")
        #expect(broken.html.hasPrefix("<meta charset=\"utf-8\"><br><ul>"))
        #expect(try imported(broken).string == "\na\nb")
    }

    @Test(arguments: ["* a\n* b", "# Heading"]) func aBlockNeverStartsMidLine(text: String) throws {
        #expect(try formats(text, before: .character("o")).plain.hasPrefix("\n"))
    }

    // MARK: The font at the insertion point

    private func styled(_ text: String, name: String?, family: String?, size: Double = 15) throws -> (FormattedPaste, NSAttributedString) {
        let style = try #require(PasteStyle(name: name, family: family, size: size))
        var paste = try #require(FormattedPaste.make(original: text, before: .unknown))
        paste.style = style
        return (paste, try imported(paste))
    }

    private func fonts(_ text: NSAttributedString) -> [NSFont] {
        var out: [NSFont] = []
        text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            out.append((value as? NSFont) ?? NSFont.userFont(ofSize: 0)!)
        }
        return out
    }

    private static let everything = "# Title\nplain **bold** *italic* [link](https://a.example) `code`\n\n- one\n  - two\n3. three"

    @Test(arguments: [
        ("Menlo-Regular", "Menlo"), ("HelveticaNeue", "Helvetica Neue"), ("TimesNewRomanPSMT", "Times New Roman"),
        ("AvenirNext-Regular", "Avenir Next"), ("HiraginoSans-W3", "Hiragino Sans"), (".AppleSystemUIFont", ".AppleSystemUIFont"),
        (".AppleSystemUIFontMonospaced-Regular", ".AppleSystemUIFontMonospaced"), (".SFNS-Regular", ".SF NS"),
    ])
    func everyRunTakesTheFamilyAndSizeAndKeepsItsOwnFormatting(name: String, family: String) throws {
        let (paste, text) = try styled(Self.everything, name: name, family: family)
        let plain = try #require(FormattedPaste.make(original: Self.everything, before: .unknown))
        #expect(paste.plain == plain.plain && paste.html == plain.html && paste.unmarked == plain.unmarked)
        #expect(text.string == (try imported(plain)).string)
        let expected = family == ".SF NS" ? ".AppleSystemUIFont" : family
        for font in fonts(text) {
            #expect(font.familyName == expected, "\(font.fontName)")
            #expect(font.pointSize == 15)
        }
        func traits(_ word: String) -> NSFontDescriptor.SymbolicTraits {
            let at = (text.string as NSString).range(of: word).location
            return (text.attribute(.font, at: at, effectiveRange: nil) as! NSFont).fontDescriptor.symbolicTraits
        }
        #expect(traits("Title").contains(.bold))
        #expect(traits("bold").contains(.bold) && !traits("bold").contains(.italic))
        #expect(!traits("plain").contains(.bold) && !traits("plain").contains(.italic))
        #expect(!traits("one").contains(.bold))
        // Hiragino has no italic face.
        if family != "Hiragino Sans" { #expect(traits("italic").contains(.italic)) }
        let at = (text.string as NSString).range(of: "link").location
        #expect(text.attribute(.link, at: at, effectiveRange: nil) != nil)
        let item = (text.string as NSString).range(of: "two").location
        #expect((text.attribute(.paragraphStyle, at: item, effectiveRange: nil) as? NSParagraphStyle)?.textLists.count == 2)
    }

    @Test(arguments: [
        ("Menlo-BoldItalic", "Menlo"), ("HelveticaNeue-Bold", "Helvetica Neue"), ("Georgia-Italic", "Georgia"),
        (".AppleSystemUIFontBold", ".AppleSystemUIFont"),
    ])
    func aBoldOrItalicCaretDoesNotMakeThePasteBoldOrItalic(name: String, family: String) throws {
        let (_, text) = try styled("plain **bold**", name: name, family: family)
        let font = fonts(text)[0]
        #expect(font.familyName == family)
        #expect(!font.fontDescriptor.symbolicTraits.contains(.bold) && !font.fontDescriptor.symbolicTraits.contains(.italic))
    }

    @Test func aLightFaceStaysItself() throws {
        let (_, text) = try styled("a **b**", name: "HelveticaNeue-Light", family: "Helvetica Neue")
        #expect(fonts(text).map(\.fontName) == ["HelveticaNeue-Light", "HelveticaNeue-Bold"])
    }

    @Test(arguments: ["Odd {Name} \\ Sans", "ヒラギノ角ゴ 🎉", "}{\\b injected"])
    func anUnusualFontNameCannotBreakTheRTF(name: String) throws {
        let (paste, text) = try styled("plain **bold**", name: nil, family: name)
        #expect(text.string == paste.plain)
        #expect(fonts(text).map(\.pointSize) == [15, 15])
        #expect(!fonts(text)[0].fontDescriptor.symbolicTraits.contains(.bold))
    }

    @Test(arguments: ["a;b", "a\nb", "a\u{0}b", "", String(repeating: "a", count: 101), ".SF NS Rounded", "Apple Color Emoji"])
    func aNameThatCannotBeUsedLeavesOnlyTheSize(name: String) throws {
        let (paste, text) = try styled("plain **bold**", name: name, family: name, size: 13.5)
        #expect(!paste.rtf.contains("\\fonttbl") && !paste.rtf.contains("\\f0"))
        #expect(text.string == paste.plain)
        #expect(fonts(text).map(\.pointSize) == [13.5, 13.5])
    }

    @Test(arguments: [5.9, 144.5, 0, -12, Double.nan, Double.infinity]) func aSizeOutOfRangeIsNoStyle(size: Double) {
        #expect(PasteStyle(name: "Menlo-Regular", family: "Menlo", size: size) == nil)
    }

    /// A regular face goes by its family name where that reads back as the same face.
    @Test(arguments: [
        ("Menlo-Regular", "Menlo", "Menlo"), ("Menlo-Bold", "Menlo", "Menlo"), ("HelveticaNeue", "Helvetica Neue", "Helvetica Neue"),
        ("TimesNewRomanPSMT", "Times New Roman", "Times New Roman"), ("HelveticaNeue-Light", "Helvetica Neue", "HelveticaNeue-Light"),
        ("HiraginoSans-W3", "Hiragino Sans", "HiraginoSans-W3"), ("HiraginoSans-W7", "Hiragino Sans", "HiraginoSans-W4"),
        (".AppleSystemUIFontBold", ".AppleSystemUIFont", ".AppleSystemUIFont"),
    ])
    func theFontTableNamesTheFamilyOnlyForTheSameFace(name: String, family: String, written: String) throws {
        let style = try #require(PasteStyle(name: name, family: family, size: 15))
        #expect(style.font == written)
        let (_, text) = try styled("plain **bold**", name: name, family: family)
        // The system font answers to a different name by each route.
        let face = written.hasPrefix(".") ? ".SFNS-Regular" : try #require(NSFont(name: written, size: 15)).fontName
        #expect(fonts(text)[0].fontName == face)
    }

    /// The space or new line from spacing is kept in front of the styled text.
    @Test(arguments: ["**a**", "- a\n- b"]) func theLeadSurvivesAStyle(text: String) throws {
        let style = PasteStyle(name: "Menlo-Regular", family: "Menlo", size: 15)
        var paste = try #require(FormattedPaste.make(original: text, before: .character("o")))
        paste.style = style
        #expect(try imported(paste).string == (paste.unmarked ?? paste.plain))
    }

    private func pastedRTF(_ rig: Rig) throws -> String {
        String(decoding: try #require(rig.board.data(forType: .rtf)), as: UTF8.self)
    }

    private static let menlo = PasteStyle(name: "Menlo-Regular", family: "Menlo", size: 15)

    @Test func aListedAppsFontIsReadOnceBeforeTheLastRecheck() async throws {
        let rig = Rig()
        rig.field.style = Self.menlo
        var postedAtRead = -1
        rig.field.onStyleRead = { postedAtRead = rig.poster.posts }
        _ = await rig.inserter.deliver(markdown, startFocus: nil)
        #expect(rig.field.styleReads == 1 && postedAtRead == 0)
        var expected = try #require(FormattedPaste.make(original: markdown, before: .unknown))
        expected.style = Self.menlo
        #expect(try pastedRTF(rig) == expected.rtf)
        #expect(rig.board.string(forType: .string) == rendered)
        #expect(rig.board.data(forType: .html) == Data(expected.html.utf8))
    }

    @Test func noFontIsReadForAnyOtherPaste() async {
        let unlisted = Rig(bundleID: "test.other")
        _ = await unlisted.inserter.deliver(markdown, startFocus: nil)
        let plain = Rig()
        _ = await plain.inserter.deliver("no formatting here", startFocus: nil)
        let terminal = PasteTargetPolicy.unconfirmedSendBundleIDs.sorted()[0]
        let shell = Rig(bundleID: terminal, formats: [terminal])
        _ = await shell.inserter.deliver(markdown, startFocus: nil)
        let split = Rig(chunks: true)
        _ = await split.inserter.deliver(String(repeating: "**bold** words ", count: 200), startFocus: nil)
        let typed = Rig(types: [listed])
        _ = await typed.inserter.deliver(markdown, startFocus: nil)
        for rig in [unlisted, plain, shell, split, typed] { #expect(rig.field.styleReads == 0) }
    }

    @Test func noFontIsReadFromASecureOrUnknownField() async {
        let secure = Rig()
        secure.field.current.isSecure = true
        let unread = Rig()
        unread.field.current.secureUnread = true
        let blind = Rig()
        blind.field.current.element = nil
        for rig in [secure, unread, blind] {
            rig.field.style = Self.menlo
            _ = await rig.inserter.deliver(markdown, startFocus: nil)
            #expect(rig.field.styleReads == 0)
        }
    }

    @Test func aTakeStartedInAPasswordFieldReadsNoFont() async throws {
        let rig = Rig()
        rig.field.style = Self.menlo
        var start = rig.field.current
        start.isSecure = true
        let result = await rig.inserter.deliver(markdown, startFocus: start)
        #expect(result.method == .paste && rig.poster.posts == 1)
        #expect(try pastedRTF(rig) == formats(markdown).rtf)
        #expect(rig.field.styleReads == 0)
    }

    /// Secure Input elsewhere leaves a confirmed ordinary field pasteable, so only the read's own guard holds it back.
    @Test func underSecureInputAPasteThatGoesOutReadsNoFont() async throws {
        let rig = Rig()
        rig.field.isSecureInputEnabled = true
        rig.field.style = Self.menlo
        let result = await rig.inserter.deliver(markdown, startFocus: nil)
        #expect(result.method == .paste && rig.poster.posts == 1)
        #expect(try pastedRTF(rig) == formats(markdown).rtf)
        #expect(rig.field.styleReads == 0)
    }

    @Test(arguments: [(markdown, true), ("**こんにちは** ok", false), ("**Grüße** 世界", true)])
    func theReadIsToldTheLengthAndWhetherTheTextIsLatin(text: String, latin: Bool) async {
        let rig = Rig()
        rig.field.before = .character(" ")
        rig.field.read = { Field.holding("Hello ") }
        rig.inserter.observeVerification { _ in }
        _ = await rig.inserter.deliver(text, startFocus: nil)
        #expect(rig.field.styleLength == 6 && rig.field.styleLatin == latin)
    }

    /// A read that fails, or runs out of its budget, answers nil.
    @Test func aFailedReadPastesAsBefore() async throws {
        let rig = Rig()
        _ = await rig.inserter.deliver(markdown, startFocus: nil)
        #expect(rig.field.styleReads == 1)
        #expect(try pastedRTF(rig) == formats(markdown).rtf)
    }

    /// A real Cocoa text view in another font: the pasted run and what is typed after it take the field's font.
    @Test func aCocoaTextViewKeepsItsFontThroughThePasteAndAfterIt() throws {
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        view.isRichText = true
        let font = try #require(NSFont(name: "Georgia", size: 15))
        view.textStorage?.setAttributedString(NSAttributedString(string: "Before ", attributes: [.font: font]))
        view.setSelectedRange(NSRange(location: 7, length: 0))
        let (paste, _) = try styled("the **draft** now", name: font.fontName, family: font.familyName)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setData(Data(paste.rtf.utf8), forType: .rtf)
        #expect(view.readSelection(from: board))
        #expect(view.string == "Before the draft now")
        let storage = try #require(view.textStorage)
        func at(_ word: String) -> NSFont? {
            storage.attribute(.font, at: (view.string as NSString).range(of: word).location, effectiveRange: nil) as? NSFont
        }
        #expect(at("the")?.fontName == "Georgia" && at("the")?.pointSize == 15)
        #expect(at("draft")?.fontName == "Georgia-Bold" && at("draft")?.pointSize == 15)
        #expect((view.typingAttributes[.font] as? NSFont)?.fontName == "Georgia")
        #expect((view.typingAttributes[.font] as? NSFont)?.pointSize == 15)
    }

    // MARK: The pasteboard

    @Test func aListedAppGetsHTMLRTFAndPlainTextOnOneItem() async throws {
        let rig = Rig()
        let result = await rig.inserter.deliver(markdown, startFocus: nil)
        #expect(result.method == .paste)
        let items = try #require(rig.board.pasteboardItems)
        #expect(items.count == 1)
        let types = items[0].types
        #expect(richTypes.allSatisfy(types.contains))
        #expect(PasteboardSession.transientMarkers.allSatisfy { types.contains(.init($0)) })
        let expected = try #require(FormattedPaste.make(original: markdown, before: .unknown))
        #expect(rig.board.string(forType: .string) == rendered)
        #expect(rig.board.data(forType: .html) == Data(expected.html.utf8))
        #expect(rig.board.data(forType: .rtf) == Data(expected.rtf.utf8))
        // What History, the Copy card and Paste Last hold is the Markdown.
        #expect(result.finalText == markdown && result.fieldText == rendered)
        #expect(rig.inserter.lastDelivered == markdown)
    }

    /// The promise as it was before formatting existed: the markers, then the one plain string.
    private func plainItem(_ text: String) throws -> (types: [NSPasteboard.PasteboardType], data: [String: Data]) {
        let rig = Rig()
        let item = NSPasteboardItem()
        for marker in PasteboardSession.transientMarkers { item.setData(Data(), forType: .init(marker)) }
        item.setString(text, forType: .string)
        rig.board.clearContents()
        try #require(rig.board.writeObjects([item]))
        return (try #require(rig.board.pasteboardItems?.first?.types), rig.contents())
    }

    @Test(arguments: [(listed, false, markdown), (listed, true, "2 * 3 * 4 and snake_case_name"), ("test.other", false, markdown)])
    func anythingElseIsByteForByteThePlainPaste(bundleID: String, isListed: Bool, text: String) async throws {
        let rig = Rig(bundleID: bundleID, formats: isListed ? [bundleID] : [listed + ".else"])
        rig.field.before = .character("o")
        let result = await rig.inserter.deliver(text, startFocus: nil)
        let reference = try plainItem(" " + text)
        #expect(rig.board.pasteboardItems?.count == 1)
        #expect(rig.board.pasteboardItems?.first?.types == reference.types)
        #expect(rig.contents() == reference.data)
        #expect(result.finalText == " " + text && result.fieldText == nil)
    }

    @Test(arguments: richTypes) func oneReadOfAnyTypeIsOneReceipt(first: NSPasteboard.PasteboardType) async throws {
        let rig = Rig()
        let session = PasteboardSession(
            pasteboard: SystemPasteboard(rig.board), poster: rig.poster, schedule: { _, work in rig.scheduled.append(work) },
            boundedSnapshotsOnly: false)
        try rig.seed()
        let original = SystemPasteboard(rig.board).snapshot()
        let paste = try formats(markdown)
        #expect(session.paste(paste.plain, keyCode: 9, targetPID: nil, formatted: paste))
        #expect(session.readCount == 0 && session.firstReceiptMs == nil)
        #expect(rig.board.data(forType: first) != nil)
        #expect(session.readCount == 1 && session.firstReceiptMs != nil)
        for type in richTypes { #expect(rig.board.data(forType: type) != nil) }
        #expect(session.readCount == 1)
        await rig.restore()
        #expect(!session.isRestorePending)
        #expect(SystemPasteboard(rig.board).snapshot() == original)
    }

    @Test func theAppsOwnReadOfTheClipboardIsNotAReceipt() throws {
        let rig = Rig()
        let access = SystemPasteboard(rig.board)
        let reads = PasteReceipts()
        _ = reads.arm()
        access.writePromise(try formats(markdown), markers: []) { _ = reads.read() }
        #expect(access.currentString() == rendered)
        #expect(reads.readCount == 0)
    }

    @Test func thePreviousClipboardComesBackAsItWas() async throws {
        let rig = Rig()
        try rig.seed()
        let original = SystemPasteboard(rig.board).snapshot()
        _ = await rig.inserter.deliver(markdown, startFocus: nil)
        #expect(rig.board.data(forType: .html) != nil)
        await rig.restore()
        #expect(SystemPasteboard(rig.board).snapshot() == original)
        #expect(!rig.inserter.isRestorePending)
    }

    // MARK: Read-back and Send after inserting

    /// Delivers, then lets the field hold `shown(before)` and waits for the verdict.
    private func verdict(of text: String, field shown: String, sends: Bool = true) async -> (PasteVerdict?, Int) {
        let rig = Rig(sends: sends)
        var holds = "Hello "
        rig.field.before = .character(" ")
        rig.field.read = { Field.holding(holds) }
        rig.poster.onPost = { holds += shown }
        var verdicts: [PasteVerification] = []
        rig.inserter.observeVerification { verdicts.append($0) }
        let result = await rig.inserter.deliver(text, startFocus: rig.field.current)
        rig.inserter.armReturn(after: result)
        await rig.inserter.waitForVerification()
        return (verdicts.first?.verdict, rig.poster.returns)
    }

    @Test func aFieldShowingTheRenderedTextConfirmsAndSends() async {
        let (verdict, returns) = await verdict(of: markdown, field: rendered)
        #expect(verdict == .confirmed)
        #expect(returns == 1)
    }

    @Test(arguments: ["• one\n• two\n1. three\n2. four", "one\ntwo\nthree\nfour", "onetwothreefour"])
    func aListConfirmsWithOrWithoutItsMarkersInTheFieldText(shown: String) async {
        let (verdict, returns) = await verdict(of: "- **one**\n- two\n1. three\n2. four", field: shown)
        #expect(verdict == .confirmed)
        #expect(returns == 1)
    }

    /// An editor that turns the paste back into Markdown took it, so it is never "didn't land", but nothing is sent.
    @Test func aFieldShowingSomethingElseIsNeverReportedAsNotLanded() async {
        let (verdict, returns) = await verdict(of: "- one\n- two", field: "<ul> something the app made of it </ul>")
        #expect(verdict == .unknown)
        #expect(returns == 0)
    }

    @Test func anUnchangedFieldIsStillNotLanded() async {
        let (verdict, returns) = await verdict(of: markdown, field: "")
        #expect(verdict == .notLanded)
        #expect(returns == 0)
    }

    /// A real Cocoa text view takes the paste off the private pasteboard, and its own text is what the read-back sees.
    @Test(arguments: ["Send the **draft** to [Sam](https://a.example)", "## List\n- **one**\n- two\n  - three\n1. four\n2. five"])
    func aCocoaTextViewTakesTheFormattingAndTheReadBackConfirmsIt(text: String) async throws {
        let rig = Rig(sends: true)
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        view.isRichText = true
        rig.field.before = .start
        rig.field.read = {
            var reading = Field.holding(view.string)
            reading.selection = view.selectedRange()
            return reading
        }
        var verdicts: [PasteVerification] = []
        rig.inserter.observeVerification { verdicts.append($0) }
        let result = await rig.inserter.deliver(text, startFocus: rig.field.current)
        // No suspension since `deliver` returned, so the read-back hasn't looked yet.
        #expect(view.readSelection(from: rig.board))
        rig.inserter.armReturn(after: result)
        await rig.inserter.waitForVerification()
        #expect(verdicts.first?.verdict == .confirmed)
        #expect(verdicts.first?.receiptMs != nil)
        #expect(rig.poster.returns == 1)
        #expect(!view.string.contains("*") && !view.string.contains("#") && !view.string.contains("]("))
        let storage = try #require(view.textStorage)
        let word = (view.string as NSString).range(of: text.hasPrefix("##") ? "one" : "draft").location
        let font = try #require(storage.attribute(.font, at: word, effectiveRange: nil) as? NSFont)
        #expect(font.fontDescriptor.symbolicTraits.contains(.bold))
    }

    // MARK: Which pastes stay plain

    @Test func typeInsteadOfPasteWinsOverFormatting() async {
        let rig = Rig(types: [listed])
        let count = rig.board.changeCount
        let result = await rig.inserter.deliver(markdown, startFocus: nil)
        #expect(result.method == .typed && result.finalText == markdown && result.fieldText == nil)
        #expect(rig.poster.typed == markdown && rig.poster.posts == 0)
        #expect(rig.board.changeCount == count)
    }

    @Test(arguments: PasteTargetPolicy.unconfirmedSendBundleIDs.sorted()) func terminalsStayPlain(bundleID: String) async {
        let rig = Rig(bundleID: bundleID, formats: [bundleID])
        let result = await rig.inserter.deliver(markdown, startFocus: nil)
        #expect(result.fieldText == nil)
        #expect(rig.board.data(forType: .html) == nil && rig.board.data(forType: .rtf) == nil)
        #expect(rig.board.string(forType: .string) == markdown)
    }

    @Test func aSplitPasteStaysPlain() async {
        let rig = Rig(chunks: true)
        let long = String(repeating: "**bold** words ", count: 200)
        var sawRich = false
        var first: [NSPasteboard.PasteboardType] = []
        rig.poster.onPost = {
            first = rig.board.pasteboardItems?.first?.types ?? []
            sawRich = sawRich || first.contains(.html) || first.contains(.rtf)
        }
        let result = await rig.inserter.deliver(long, startFocus: nil)
        #expect(rig.poster.posts > 0 && first.contains(.string))
        #expect(!sawRich && result.fieldText == nil)
    }

    @Test func aPasswordFieldIsUnchanged() async {
        let rig = Rig()
        rig.field.current.isSecure = true
        let count = rig.board.changeCount
        let result = await rig.inserter.deliver(markdown, startFocus: nil)
        #expect(result.outcome == .secureDiscard && result.finalText.isEmpty)
        #expect(rig.board.changeCount == count && rig.poster.posts == 0)
    }

    @Test func pasteLastFollowsTheAppItPastesInto() async {
        let rig = Rig()
        _ = await rig.inserter.deliver(markdown, startFocus: nil)
        #expect(rig.board.data(forType: .html) != nil)
        await rig.restore()
        // The same field right after the first paste, so spacing puts a space in front, in both forms.
        let again = await rig.inserter.pasteLast()
        #expect(again?.finalText == " " + markdown && again?.fieldText == " " + rendered)
        #expect(rig.board.data(forType: .html)?.starts(with: Data("<meta charset=\"utf-8\">&nbsp;".utf8)) == true)
        #expect(rig.board.string(forType: .string) == " " + rendered)
        await rig.restore()
        rig.field.current.bundleID = "test.other"
        let plain = await rig.inserter.pasteLast()
        #expect(plain?.fieldText == nil)
        #expect(rig.board.data(forType: .html) == nil)
        #expect(rig.board.string(forType: .string) == markdown)
    }

    @Test func copyLastGivesTheMarkdown() async {
        let rig = Rig()
        _ = await rig.inserter.deliver(markdown, startFocus: nil)
        #expect(rig.inserter.copyLast())
        #expect(rig.board.string(forType: .string) == markdown)
        #expect(rig.board.data(forType: .html) == nil)
    }

    // MARK: Settings

    @Test func theListIsEmptyByDefaultAndKeptByBundleID() throws {
        let name = TestDefaults.name("FormattedPasteTests")
        let defaults = try #require(TestDefaults.suite(name))
        #expect(FormattedPasteSettings(defaults: defaults).bundleIDs.isEmpty)
        let model = SettingsModel(defaults: defaults)
        model.addFormattedPaste(bundleID: "test.b")
        model.addFormattedPaste(bundleID: "test.a")
        model.addFormattedPaste(bundleID: "")
        #expect(model.formattedPasteBundleIDs == ["test.a", "test.b"])
        #expect(defaults.stringArray(forKey: "formattedPasteBundleIDs") == ["test.a", "test.b"])
        #expect(SettingsModel(defaults: defaults).formattedPasteBundleIDs == model.formattedPasteBundleIDs)
        model.removeFormattedPaste(bundleID: "test.a")
        #expect(!FormattedPasteSettings(defaults: defaults).isEnabled(bundleID: "test.a"))
        #expect(FormattedPasteSettings(defaults: defaults).isEnabled(bundleID: "test.b"))
        model.addFormattedPasteApplication(at: URL(fileURLWithPath: "/tmp/NotAnApp.txt"))
        #expect(model.formattedPasteError != nil)
        #expect(model.formattedPasteBundleIDs == ["test.b"])
    }
}
