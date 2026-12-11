import Foundation

extension TextMetrics {
    /// Words by Unicode segmentation, so text written without spaces (Japanese, Chinese, Thai) still counts its words.
    public static func segmentedWordCount(_ text: String) -> Int {
        var count = 0
        text.enumerateSubstrings(in: text.startIndex..., options: [.byWords, .substringNotRequired]) { _, _, _, _ in count += 1 }
        return count
    }
}
