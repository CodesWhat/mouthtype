import AppKit

/// Speaks a line to VoiceOver for UI that never takes focus, such as the pill and the delivery card.
@MainActor
protocol Announcer: AnyObject {
    func announce(_ text: String)
}

/// Posts a high-priority `.announcementRequested` on the application, so it is heard even though no window is key.
@MainActor
final class SystemAnnouncer: Announcer {
    func announce(_ text: String) {
        guard !text.isEmpty else { return }
        NSAccessibility.post(
            element: NSApplication.shared, notification: .announcementRequested,
            userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}

extension PillMessage {
    /// What VoiceOver hears for this message: the headline, then the detail when there is one.
    var spokenText: String {
        guard let detail, !detail.isEmpty else { return headline }
        return "\(headline). \(detail)"
    }
}

extension DeliveryCard {
    /// What VoiceOver hears for this card: the header's lines read as sentences, then the pill's error line when it says
    /// something the header doesn't.
    var spokenHeader: String {
        var lines = header.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        if let spokenDetail { lines.append(spokenDetail) }
        if let pill = pillMessage, pill.isError, !lines.contains(pill.headline) { lines.append(pill.headline) }
        return Self.spoken(lines.joined(separator: ". "))
    }
}
