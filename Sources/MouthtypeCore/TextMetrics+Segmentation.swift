import Foundation

extension TextMetrics {
    /// Words by Unicode segmentation, so text written without spaces (Japanese, Chinese, Thai) still counts its words.
    public static func segmentedWordCount(_ text: String) -> Int {
        var count = 0
        text.enumerateSubstrings(in: text.startIndex..., options: [.byWords, .substringNotRequired]) { _, _, _, _ in count += 1 }
        return count
    }

    /// The count Stats keeps. Text with Chinese, Japanese or Thai in it is counted by segmentation, because splitting on
    /// whitespace reads a whole sentence as one word. Other text keeps the whitespace count it has always had.
    public static func spokenWordCount(_ text: String) -> Int {
        text.contains(where: TextScript.isSpaceless) ? segmentedWordCount(text) : wordCount(text)
    }
}
