import AppKit

@MainActor final class MeetingMenuSection: NSObject, MenuSection {
    private let phase: @MainActor () -> MeetingController.Phase
    private let hasRecordings: @MainActor () -> Bool
    private let start: @MainActor () -> Void
    private let stop: @MainActor () -> Void
    private let show: @MainActor () -> Void
    private let recordItem = NSMenuItem(title: "Record Meeting\u{2026}", action: nil, keyEquivalent: "")
    private let recordingsItem = NSMenuItem(title: "Show Meeting Recordings", action: nil, keyEquivalent: "")
    var items: [NSMenuItem] { [recordItem, recordingsItem] }

    init(
        phase: @escaping @MainActor () -> MeetingController.Phase, hasRecordings: @escaping @MainActor () -> Bool,
        start: @escaping @MainActor () -> Void, stop: @escaping @MainActor () -> Void, show: @escaping @MainActor () -> Void
    ) {
        self.phase = phase
        self.hasRecordings = hasRecordings
        self.start = start
        self.stop = stop
        self.show = show
        super.init()
        recordItem.target = self
        recordItem.action = #selector(record)
        recordingsItem.target = self
        recordingsItem.action = #selector(showRecordings)
        refresh()
    }

    convenience init(meeting: MeetingController) {
        self.init(
            phase: { meeting.phase }, hasRecordings: { meeting.hasRecordings }, start: { meeting.start() }, stop: { meeting.stop() },
            show: { meeting.showRecordings() })
    }

    func refresh() {
        let phase = phase()
        recordItem.title = phase == .recording ? "Stop Meeting Recording" : "Record Meeting\u{2026}"
        recordItem.isEnabled = phase != .starting
        recordingsItem.isHidden = !hasRecordings()
    }

    @objc private func record() { phase() == .recording ? stop() : start() }
    @objc private func showRecordings() { show() }
}
