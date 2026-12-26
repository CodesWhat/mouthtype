import Foundation

/// The consumers that record from the one shared microphone.
enum CaptureOwner: Sendable, Equatable {
    case dictation, setupTest, setupCheck, voiceEdit, selfTest
}

/// One start's claim on the capture. `AudioCapture` records for a single lease at a time: a start under another
/// lease throws `CaptureError.busy`, and stop, cancel and the partial reads act only for the lease that started.
struct CaptureLease: Sendable, Equatable {
    let owner: CaptureOwner
    private let id = UUID()

    init(owner: CaptureOwner) {
        self.owner = owner
    }
}
