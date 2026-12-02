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
    /// What VoiceOver hears for this card: the header's lines read as sentences.
    var spokenHeader: String {
        header.split(separator: "\n", omittingEmptySubsequences: true).joined(separator: ". ")
    }
}
