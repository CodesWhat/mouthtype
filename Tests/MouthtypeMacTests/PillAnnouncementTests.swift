import AppKit
import Testing
@testable import MouthtypeMac

@MainActor
private final class RecordingAnnouncer: Announcer {
    var spoken: [String] = []
    func announce(_ text: String) { spoken.append(text) }
}

@MainActor
private final class NullSurface: CardSurface {
    func render(_ state: CardViewState?) {}
}

@MainActor
private final class NullClipboard: ClipboardWriting {
    func write(_ text: String) {}
}

@MainActor
@Suite struct PillAnnouncementTests {
    private func makePill(_ announcer: RecordingAnnouncer) -> PillController {
        _ = NSApplication.shared
        let defaults = UserDefaults(suiteName: "pill-announcement-test-\(UUID().uuidString)")!
        let pill = PillController(level: { .silence }, defaults: defaults)
        pill.announcer = announcer
        return pill
    }

    @Test func anErrorMessageAnnouncesTitleAndDetailOnce() {
        let announcer = RecordingAnnouncer()
        let pill = makePill(announcer)
        pill.showMessage(PillMessage("Transcription failed", detail: "The audio is saved in history", isError: true))
        #expect(announcer.spoken == ["Transcription failed. The audio is saved in history"])
        pill.hide()
    }

    @Test func anErrorWithoutDetailAnnouncesTheTitle() {
        let announcer = RecordingAnnouncer()
        let pill = makePill(announcer)
        pill.showMessage("No microphone found", isError: true)
        #expect(announcer.spoken == ["No microphone found"])
        pill.hide()
    }

    @Test func aRoutineMessageAnnouncesNothing() {
        let announcer = RecordingAnnouncer()
        let pill = makePill(announcer)
        pill.showMessage(PillMessage("Copied"))
        pill.showCardMessage(PillMessage("Paste failed", isError: true))
        #expect(announcer.spoken.isEmpty)
        pill.hide()
    }

    @Test func presentingACardAnnouncesItsHeader() {
        let announcer = RecordingAnnouncer()
        let presenter = DeliveryCardPresenter(surface: NullSurface(), clipboard: NullClipboard(), clock: FakeClock(start: 0))
        presenter.announcer = announcer
        presenter.present(.notLanded("hello"))
        #expect(announcer.spoken == ["Paste didn't land. The field didn't change"])
        presenter.present(.nowhere("hello"))
        #expect(announcer.spoken.last == "Nothing to paste into. Your text is safe" && announcer.spoken.count == 2)
        presenter.dismiss()
        #expect(announcer.spoken.count == 2)
    }
}
