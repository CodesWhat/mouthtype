import Foundation
import Testing

@testable import MouthtypeCore

private typealias Span = MarkdownDocument.Span
private typealias Line = MarkdownDocument.Line

@Suite struct MarkdownDocumentTests {
    private func lines(_ text: String) -> [Line]? { MarkdownDocument.read(text)?.lines }

    @Test func eachInlineFormIsRead() {
        #expect(lines("**bold**") == [Line(.text, [Span("bold", bold: true)])])
        #expect(lines("__two words__") == [Line(.text, [Span("two words", bold: true)])])
        #expect(lines("*italic*") == [Line(.text, [Span("italic", italic: true)])])
        #expect(lines("_italic_") == [Line(.text, [Span("italic", italic: true)])])
        #expect(lines("***both***") == [Line(.text, [Span("both", bold: true, italic: true)])])
        #expect(lines("`a_b * c`") == [Line(.text, [Span("a_b * c", code: true)])])
        #expect(lines("``a ` b``") == [Line(.text, [Span("a ` b", code: true)])])
        #expect(
            lines("see [the docs](https://example.com/a_(b)).") == [
                Line(.text, [Span("see "), Span("the docs", link: "https://example.com/a_(b)"), Span(".")])
            ])
    }

    @Test func emphasisNestsAndCrossesLinksAndCode() {
        #expect(
            lines("**a *b* c**") == [
                Line(.text, [Span("a ", bold: true), Span("b", bold: true, italic: true), Span(" c", bold: true)])
            ])
        #expect(
            lines("*a **b** c*") == [
                Line(.text, [Span("a ", italic: true), Span("b", bold: true, italic: true), Span(" c", italic: true)])
            ])
        #expect(lines("**[x](https://a.example)**") == [Line(.text, [Span("x", bold: true, link: "https://a.example")])])
        #expect(
            lines("[**x** y](mailto:a@b.example)") == [
                Line(.text, [Span("x", bold: true, link: "mailto:a@b.example"), Span(" y", link: "mailto:a@b.example")])
            ])
        #expect(lines("**run `x`**") == [Line(.text, [Span("run ", bold: true), Span("x", bold: true, code: true)])])
        #expect(lines("(**Note:** yes)") == [Line(.text, [Span("("), Span("Note:", bold: true), Span(" yes)")])])
    }

    @Test(arguments: [
        ("# Title", 1), ("## Title", 2), ("###### Title", 6),
    ])
    func headingsAreRead(text: String, level: Int) {
        #expect(lines(text) == [Line(.heading(level), [Span("Title")])])
    }

    @Test func listsAreReadWithOneNestedLevel() {
        #expect(lines("- a\n- b") == [Line(.bullet(level: 0), [Span("a")]), Line(.bullet(level: 0), [Span("b")])])
        #expect(lines("* a\n* b")?.map(\.kind) == [.bullet(level: 0), .bullet(level: 0)])
        #expect(lines("3. a\n4. b")?.map(\.kind) == [.number(3, level: 0), .number(4, level: 0)])
        #expect(
            lines("- a\n  - b\n  - c\n- d")?.map(\.kind) == [
                .bullet(level: 0), .bullet(level: 1), .bullet(level: 1), .bullet(level: 0),
            ])
        #expect(
            lines("1. a\n   - b\n2. c\n   - d")?.map(\.kind) == [
                .number(1, level: 0), .bullet(level: 1), .number(2, level: 0), .bullet(level: 1),
            ])
        #expect(lines("- a\n  - b")?.map(\.kind) == [.bullet(level: 0), .bullet(level: 1)])
        #expect(lines("Buy:\n- **milk**\n- eggs\nThanks")?.map(\.kind) == [.text, .bullet(level: 0), .bullet(level: 0), .text])
    }

    @Test func plainTextKeepsTheWordsAndLinesAndMarksListItems() throws {
        let document = try #require(MarkdownDocument.read("## Plan\n\nDo **this**:\n- one\n  - two\n- [three](https://a.example)\n\n1. four\n2. `five`\n"))
        #expect(document.plainText() == "Plan\n\nDo this:\n• one\n  • two\n• three\n\n1. four\n2. five\n")
        #expect(document.plainText(markers: false) == "Plan\n\nDo this:\none\ntwo\nthree\n\nfour\nfive\n")
        #expect(MarkdownDocument.read("**a**\r\nb")?.plainText() == "a\nb")
    }

    /// Dictated text that must paste exactly as typed.
    @Test(arguments: [
        "Just a sentence.", "Two\nlines\n\nand a paragraph.", "2 * 3 * 4", "2*3*4", "5 * 3 = 15", "a lone * here", "a lone _ here",
        "snake_case_name", "set __init__ and __main__", "def __init__(self):", "a**b**", "*.swift", "delete *.tmp and *.log",
        "copy src/*.c to dst/*", "match **/*.md and src/**", "f(*args, **kwargs)", "price* see note*", "#1", "#hashtag and #2",
        "issue # 5", "It was - 5 degrees outside", "- 5 degrees", "- only one item", "1. only one item",
        "1984. That was the year\n2001. Then this", "- a\n1. b", "- - -", "* * *", "**unclosed", "unclosed**", "*unclosed",
        "`unclosed", "**bold*", "** spaced **", "[text](unclosed", "[text] (https://a.example)", "[text]", "meet at 10:30, not 11:15",
        "/Users/me/my_file_name.txt", "C:\\Users\\me\\*.txt", "https://example.com/_foo_/**bar**", "mailto:a_b_c@example.com",
        "~~struck~~", "<b>html</b>", "![picture](https://a.example/b.png)", "```\n**code**\n- a\n- b\n```", "```\nopen fence\n**x**",
        "    **indented**\n    code", "- a\n  - b\n    - c", "` spaced `", "snake_case and *.h",
    ])
    func unsupportedOrAmbiguousTextStaysAsTyped(text: String) {
        #expect(MarkdownDocument.read(text) == nil)
    }

    /// Losing a character that was said is worse than missing some formatting, in any script.
    @Test(arguments: [
        "单价*数量*税率", "报告_最终_版本.docx", "(*) required, see (*) below", "the '*' wildcard and the '*' key",
        "Type \"_\" or \"_\" here", "call ***-***-1234",
        "単価*数量*税率で計算", "報告書_最終_版.pdf", "（*）は必須、（*）は任意", "「*」と「*」の違い", "（**）と（**）", "詳細は（*1）を参照。（*2）",
        "단가*수량*세율", "보고서_최종_버전.docx", "'*' 키와 '*' 기호",
        "ราคา*จำนวน*ภาษี", "รายงาน_ฉบับ_สุดท้าย.docx", "กด (*) แล้วกด (*)",
        "السعر*الكمية*الضريبة", "تقرير_نهائي_نسخة.docx", "اضغط (*) ثم (*)",
        "कीमत*मात्रा*कर", "रिपोर्ट_अंतिम_संस्करण.docx", "'_' या '_' दबाएँ",
        "Preis*Menge*Steuer", "Lehrer*innen und Schüler*innen", "Die Zeichen „*“ und „*“", "Die Zeichen »*« und »*«",
        "the ”*” sign and the ”*” sign", "les touches « * » et « * »", "Feld <*> oder <*>",
        "card ****-****-1234", "SSN ***-**-6789", "PIN **-**", "int (*fn)(void*)", "*args in src/*", "copy *-old to backup-*",
        "[*] and [*]", "*see (a* b)",
        "it's 5` 10`` for feet and inches", "it's 5`10``, 6`2``", "the ` key and the ` key", "(`) or (`)", "'`' or '`'",
        "press `,` or `.`", "type `*` or `**` here", "[*](https://a.example) [](https://a.example)",
        "007. Bond\n008. Moneypenny", "[x](https://-ü-.example/)",
        "x 5`a *b` or 6`c* d`", "`x *y`5 or `z* w`5", "**fn) x**",
    ])
    func nothingSaidIsReadAsAMarker(text: String) {
        #expect(MarkdownDocument.read(text) == nil)
    }

    @Test(arguments: [
        ("这是**重要**的", "这是重要的"), ("ไม่**สำคัญ**มาก", "ไม่สำคัญมาก"), ("「*注意*」", "「注意」"), ("（**必須**）", "（必須）"),
        ("运行`npm install`命令", "运行npm install命令"), ("run `/usr/bin/env` now", "run /usr/bin/env now"), ("**`x`**, `a`.", "x, a."),
        ("'**important**' and \"*this*\"", "'important' and \"this\""), ("**Note (draft):** ok", "Note (draft): ok"),
        ("*see (a) and [b]*", "see (a) and [b]"), ("**🎉** **100**", "🎉 100"),
        ("`git`을 실행", "git을 실행"), ("`npm install`를 입력", "npm install를 입력"), ("two `foo`s", "two foos"), ("call `init`()", "call init()"),
        ("`x *y`s or `z* w`s", "x *ys or z* ws"), ("**1) build**", "1) build"), ("**12) ship**", "12) ship"), ("*a) first*", "a) first"),
    ])
    func formattingBesideOtherTextIsStillRead(text: String, plain: String) {
        #expect(MarkdownDocument.read(text)?.plainText() == plain)
    }

    @Test(arguments: [
        ("https://a.example/café?q=ü", "https://a.example/caf%C3%A9?q=%C3%BC"),
        ("https://a.example/caf%C3%A9?q=%C3%BC", "https://a.example/caf%C3%A9?q=%C3%BC"),
        ("https://a.example/100%|x", "https://a.example/100%25%7Cx"),
        ("https://bücher.example", "https://xn--bcher-kva.example"),
        ("https://user@例え.jp:8080/パス#節", "https://user@xn--r8jz45g.jp:8080/%E3%83%91%E3%82%B9#%E7%AF%80"),
        ("mailto:jürgen@bücher.example?subject=Grüße", "mailto:j%C3%BCrgen@xn--bcher-kva.example?subject=Gr%C3%BC%C3%9Fe"),
    ])
    func linkAddressesAreCarriedInASCII(address: String, encoded: String) {
        #expect(lines("[x](\(address))") == [Line(.text, [Span("x", link: encoded)])])
    }

    @Test(arguments: [
        "[x](ftp://a.example)", "[x](file:///etc/passwd)", "[x](javascript:alert(1))", "[x](data:text/html,hi)", "[x](x-apple:y)",
        "[x](/relative)", "[x](https://)", "[x](mailto:)", "[x](https://a.example/\"onclick)", "[x](https://a.example/<b>)",
        "[x](https://a b.example)",
    ])
    func onlyWebAndMailLinksAreRead(text: String) {
        #expect(MarkdownDocument.read(text) == nil)
        // Beside real formatting the whole construct is still text, markers and all.
        #expect(MarkdownDocument.read("**b** \(text)")?.plainText() == "b \(text)")
    }

    @Test func schemesAreReadWhateverTheirCase() {
        #expect(lines("[x](HTTPS://a.example)") == [Line(.text, [Span("x", link: "HTTPS://a.example")])])
        #expect(lines("[x](http://a.example)")?.first?.spans.first?.link == "http://a.example")
    }

    @Test func emojiRightToLeftAndSpacelessTextAreRead() {
        #expect(lines("🎉 **party 👨‍👩‍👧** time") == [Line(.text, [Span("🎉 "), Span("party 👨‍👩‍👧", bold: true), Span(" time")])])
        #expect(lines("**שלום** עולם") == [Line(.text, [Span("שלום", bold: true), Span(" עולם")])])
        #expect(lines("مرحبا *بالعالم*") == [Line(.text, [Span("مرحبا "), Span("بالعالم", italic: true)])])
        #expect(lines("これは**重要**です")?.first?.spans.map(\.bold) == [false, true, false])
    }

    @Test func textOverTheByteLimitIsNotRead() {
        let word = "**a** "
        let atLimit = String(repeating: word, count: MarkdownDocument.byteLimit / word.utf8.count)
        #expect(atLimit.utf8.count <= MarkdownDocument.byteLimit)
        #expect(MarkdownDocument.read(atLimit) != nil)
        #expect(MarkdownDocument.read(atLimit + word + word) == nil)
    }

    /// Unclosed markers must not make the read quadratic: the longest text it takes stays quick.
    @Test(arguments: ["*a ", "a* ", "**a ", "`a ", "[a](", "[", "((", "_a ", "- a\n", "**a** "])
    func theLongestTextIsStillReadQuickly(unit: String) {
        let text = String(repeating: unit, count: MarkdownDocument.byteLimit / unit.utf8.count)
        let clock = ContinuousClock()
        var best = Duration.seconds(60)
        for _ in 0..<3 { best = min(best, clock.measure { _ = MarkdownDocument.read(text) }) }
        #expect(best < TextTestSupport.budget(.milliseconds(100)), "\(unit.debugDescription) took \(best)")
    }
}
