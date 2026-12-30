import AppKit

@MainActor final class MeetingMenuSection: NSObject, MenuSection {
    private let phase: @MainActor () -> MeetingController.Phase
    private let hasRecordings: @MainActor () -> Bool
    private let start: @MainActor () -> Void
    private let stop: @MainActor () -> Void
    private let show: @MainActor () -> Void
    private let meetings: @MainActor () -> [MeetingController.Recording]
    private let open: @MainActor (URL) -> Void
    private let recordItem = NSMenuItem(title: "Record Meeting\u{2026}", action: nil, keyEquivalent: "")
    private let meetingsItem = NSMenuItem(title: "Meetings", action: nil, keyEquivalent: "")
    private let recordingsItem = NSMenuItem(title: "Show Meeting Recordings", action: nil, keyEquivalent: "")
    var items: [NSMenuItem] { [recordItem, meetingsItem] }

    init(
        phase: @escaping @MainActor () -> MeetingController.Phase, hasRecordings: @escaping @MainActor () -> Bool,
        start: @escaping @MainActor () -> Void, stop: @escaping @MainActor () -> Void, show: @escaping @MainActor () -> Void,
        meetings: @escaping @MainActor () -> [MeetingController.Recording] = { [] }, open: @escaping @MainActor (URL) -> Void = { _ in }
    ) {
        self.phase = phase
        self.hasRecordings = hasRecordings
        self.start = start
        self.stop = stop
        self.show = show
        self.meetings = meetings
        self.open = open
        super.init()
        meetingsItem.submenu = NSMenu()
        recordItem.target = self
        recordItem.action = #selector(record)
        recordingsItem.target = self
        recordingsItem.action = #selector(showRecordings)
        refresh()
    }

    convenience init(meeting: MeetingController) {
        self.init(
            phase: { meeting.phase }, hasRecordings: { meeting.hasRecordings }, start: { meeting.start() }, stop: { meeting.stop() },
            show: { meeting.showRecordings() }, meetings: { meeting.newestRecordings() }, open: { meeting.openRecording($0) })
    }

    func refresh() {
        let phase = phase()
        recordItem.title = phase == .recording ? "Stop Meeting Recording" : "Record Meeting\u{2026}"
        recordItem.isEnabled = phase != .starting
        meetingsItem.isHidden = !hasRecordings()
        guard let submenu = meetingsItem.submenu else { return }
        submenu.removeAllItems()
        for meeting in meetings() {
            let item = NSMenuItem(title: Self.title(for: meeting.startedAt), action: #selector(openMeeting(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = meeting.url
            submenu.addItem(item)
        }
        if !submenu.items.isEmpty { submenu.addItem(.separator()) }
        submenu.addItem(recordingsItem)
    }

    /// The date and time a meeting started, the way the user's settings write them.
    static func title(for date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        let format = DateFormatter()
        format.locale = locale
        format.timeZone = timeZone
        format.dateStyle = .medium
        format.timeStyle = .short
        return format.string(from: date)
    }

    @objc private func record() { phase() == .recording ? stop() : start() }
    @objc private func showRecordings() { show() }
    @objc private func openMeeting(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { open(url) }
    }
}
