import AppKit
import ImageIO
import MouthtypeCore
import SwiftUI
import UniformTypeIdentifiers

/// What the stats picture says. Built only from the report and holds only numbers, so no text from a take can reach it.
struct StatsShareContent: Equatable, Sendable {
    let minutesSaved: Double
    let words: Int
    let takes: Int
    let currentStreak: Int
    let longestStreak: Int
    let bestWPM: Int?

    init(report: StatsReport) {
        minutesSaved = report.minutesSaved
        words = report.wordsAllTime
        takes = report.dictationCount
        currentStreak = report.currentStreakDays
        longestStreak = report.longestStreakDays
        bestWPM = report.bestWPM.map { Int($0.rounded()) }
    }

    /// Stats says "Nothing saved yet" under a minute, so the picture leaves the time out.
    private var showsSaved: Bool { minutesSaved.rounded() >= 1 }

    /// The one strong number: the time saved, or the words when there is none. Nil with no takes.
    func headline(_ labels: StatsShareLabels = StatsShareLabels()) -> (value: String, caption: String)? {
        guard takes > 0 else { return nil }
        guard showsSaved else { return (StatsFormat.number(words), words == 1 ? labels.word : labels.words) }
        let suffix = " you didn’t have to type."
        return (String(StatsFormat.savedHeadline(minutes: minutesSaved).dropLast(suffix.count)), labels.savedCaption)
    }

    /// The quieter numbers. One that Stats wouldn't show is left out.
    func rows(_ labels: StatsShareLabels = StatsShareLabels()) -> [(label: String, value: String)] {
        guard takes > 0 else { return [] }
        var rows: [(label: String, value: String)] = []
        if showsSaved { rows.append((labels.wordsRow, StatsFormat.number(words))) }
        rows.append((takes == 1 ? labels.takeRow : labels.takesRow, StatsFormat.number(takes)))
        rows.append((labels.streak, StatsFormat.days(currentStreak)))
        if longestStreak > 0 { rows.append((labels.longestStreak, StatsFormat.days(longestStreak))) }
        if let bestWPM { rows.append((labels.fastest, "\(bestWPM) WPM")) }
        return rows
    }

    /// What VoiceOver says for the whole picture.
    func spoken(_ labels: StatsShareLabels = StatsShareLabels()) -> String {
        var parts = ["Mouthtype stats", labels.onThisMac]
        if let headline = headline(labels) { parts.append("\(headline.value) \(headline.caption)") }
        parts += rows(labels).map { "\($0.label): \($0.value)" }
        return parts.joined(separator: ". ") + "."
    }
}

/// The words on the picture. Replaceable so a test can lay out long ones.
struct StatsShareLabels: Sendable {
    var onThisMac = "On this Mac"
    var savedCaption = "you didn’t have to type"
    var word = "word"
    var words = "words"
    var wordsRow = "Words"
    var takeRow = "Take"
    var takesRow = "Takes"
    var streak = "Streak"
    var longestStreak = "Longest streak"
    var fastest = "Fastest speaking"
}

/// The picture itself, 600 by 315 points. It has its own colours, so theme and contrast settings don't change it.
struct StatsShareCard: View {
    static let size = CGSize(width: 600, height: 315)
    static let scale: CGFloat = 2
    static let strongWidth: CGFloat = 240
    static let labelWidth: CGFloat = 134
    static let valueWidth: CGFloat = 128
    /// Each row has the same room, so five two-line labels still fit under the header, with a gap between rows.
    static let rowHeight: CGFloat = 40
    static let rowGap: CGFloat = 6
    /// The sizes text starts at, and how far each may shrink to fit. A test checks that the longest ones do.
    static let labelType = (size: CGFloat(17), shrink: CGFloat(0.5))
    static let valueType = (size: CGFloat(20), shrink: CGFloat(0.3))

    private static let paper = Color(.sRGB, red: 1, green: 1, blue: 1, opacity: 1)
    private static let ink = Color(.sRGB, red: 0x1D / 255.0, green: 0x1D / 255.0, blue: 0x1F / 255.0, opacity: 1)
    private static let quiet = Color(.sRGB, red: 0x45 / 255.0, green: 0x45 / 255.0, blue: 0x4A / 255.0, opacity: 1)
    private static let hair = Color(.sRGB, red: 0, green: 0, blue: 0, opacity: 0.12)

    let content: StatsShareContent
    var labels = StatsShareLabels()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if let mark = SidebarMark.art {
                    Image(nsImage: mark).resizable().interpolation(.high).frame(width: SidebarMark.size, height: SidebarMark.size)
                }
                Text("mouthtype").font(DesignFont.serif(24)).foregroundStyle(Self.ink)
                Spacer(minLength: 12)
                Text(labels.onThisMac).font(DesignFont.sans(16)).foregroundStyle(Self.quiet)
                    .lineLimit(2).minimumScaleFactor(0.5).multilineTextAlignment(.trailing)
            }
            Rectangle().fill(Self.hair).frame(height: 1).padding(.top, 14)
            HStack(spacing: 24) {
                strong.frame(width: Self.strongWidth, alignment: .leading)
                VStack(spacing: 0) {
                    let rows = content.rows(labels)
                    ForEach(rows.indices, id: \.self) { row(rows[$0]).frame(maxHeight: Self.rowHeight - Self.rowGap).frame(height: Self.rowHeight) }
                }
                .frame(maxWidth: .infinity)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(EdgeInsets(top: 32, leading: 32, bottom: 0, trailing: 32))
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Self.paper)
        .environment(\.colorScheme, .light)
    }

    @ViewBuilder private var strong: some View {
        if let headline = content.headline(labels) {
            VStack(alignment: .leading, spacing: 2) {
                Text(headline.value).font(DesignFont.sans(68, .semibold)).foregroundStyle(Self.ink)
                    .lineLimit(1).minimumScaleFactor(0.2)
                Text(headline.caption).font(DesignFont.sans(20)).foregroundStyle(Self.ink)
                    .lineLimit(3).minimumScaleFactor(0.5)
            }
        }
    }

    private func row(_ row: (label: String, value: String)) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(row.label).font(DesignFont.sans(Self.labelType.size)).foregroundStyle(Self.quiet)
                .lineLimit(2).minimumScaleFactor(Self.labelType.shrink)
                .frame(width: Self.labelWidth, alignment: .leading)
            Text(row.value).font(DesignFont.sans(Self.valueType.size, .semibold)).foregroundStyle(Self.ink)
                .lineLimit(1).minimumScaleFactor(Self.valueType.shrink)
                .frame(width: Self.valueWidth, alignment: .trailing)
        }
    }

    /// The picture as PNG data at 2x, with no EXIF, text or time chunk.
    static func png(_ content: StatsShareContent) -> Data? {
        let renderer = ImageRenderer(content: StatsShareCard(content: content))
        renderer.scale = scale
        renderer.isOpaque = true
        let data = NSMutableData()
        guard let image = renderer.cgImage,
            let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? withoutMetadata(data as Data) : nil
    }

    /// ImageIO adds an EXIF chunk by itself, so that and any text or time chunk is dropped. Nil for a malformed PNG.
    private static func withoutMetadata(_ png: Data) -> Data? {
        let bytes = [UInt8](png)
        var kept = Data(bytes.prefix(8))
        var at = 8
        while at + 12 <= bytes.count {
            let length = bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
            let end = at + 12 + length
            guard end <= bytes.count else { return nil }
            let type = String(decoding: bytes[at + 4..<at + 8], as: UTF8.self)
            if !["eXIf", "tEXt", "zTXt", "iTXt", "tIME"].contains(type) { kept.append(contentsOf: bytes[at..<end]) }
            at = end
        }
        return at == bytes.count ? kept : nil
    }
}
