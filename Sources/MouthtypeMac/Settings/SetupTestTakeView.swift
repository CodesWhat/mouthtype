import AppKit
import MouthtypeCore
import SwiftUI

/// What Setup's test take card shows: how the take is going, then what one short recording heard and how loud it was. The
/// card's buttons are in `SetupView`.
struct SetupTestTakeView: View {
    var take: SetupTestTake

    var body: some View {
        VStack(spacing: 8) {
            switch take.owner == .settings ? .idle : take.state {
            case .idle:
                if take.isBusy {
                    note("A microphone test is running in Settings.")
                } else {
                    note("Optional. Records a few seconds here.")
                }
            case .recording:
                SetupProgressBar(fraction: take.level).frame(maxWidth: 320)
                    .accessibilityHidden(true)
                note(take.owner == .setup ? "Listening… Press Stop when you’re done." : "Listening…")
            case .transcribing:
                ProgressView().controlSize(.small).accessibilityLabel("Transcribing the test take")
            case let .finished(outcome):
                result(outcome)
            case let .failed(message):
                Text(message).font(DesignFont.sans(SetupView.bodySize)).foregroundStyle(DesignPalette.sideDanger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("setup-test-take-panel")
    }

    @ViewBuilder private func result(_ outcome: SetupTestTake.Outcome) -> some View {
        let mic = outcome.micName.flatMap { $0.isEmpty ? nil : $0 } ?? "your microphone"
        if outcome.heardSpeech {
            Text("\u{201C}\(outcome.transcript)\u{201D}").font(DesignFont.sans(16)).foregroundStyle(DesignPalette.ink)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                .accessibilityIdentifier("setup-test-take-transcript")
        } else {
            Text(outcome.kind == .noSignal ? "Nothing came in from \(mic)." : "\(mic) picked up sound but no speech.")
                .font(DesignFont.sans(SetupView.bodySize, .medium)).foregroundStyle(DesignPalette.sideDanger)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("setup-test-take-silent")
            Button("Open Sound settings…") { NSWorkspace.shared.open(DictationController.soundSettingsURL) }
                .buttonStyle(.designSecondary)
            note("Input peak \(Int(outcome.peakDb.rounded())) dB from \(mic).")
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(DesignFont.sans(SetupView.noteSize)).foregroundStyle(DesignPalette.ink2)
            .fixedSize(horizontal: false, vertical: true)
    }
}
