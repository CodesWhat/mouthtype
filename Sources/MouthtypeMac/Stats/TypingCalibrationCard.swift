import AppKit
import MouthtypeCore
import SwiftUI

/// The typing speed the time-saved numbers compare against, with an explicit way to measure it. Nothing runs until Start, the
/// text typed is never kept, and nothing is sent anywhere. The accepted speed is the only thing stored.
struct TypingCalibrationCard: View {
    var model: TypingCalibrationModel
    @FocusState private var fieldFocused: Bool
    /// The window hosting this card, so only its losing key status cancels a run.
    @State private var hostWindow: NSWindow?

    /// Another window (the menu bar menu, a panel) resigning key must not cancel a run in this one.
    static func shouldCancel(onResign resigning: AnyObject?, host: NSWindow?) -> Bool {
        guard let host, let resigning else { return false }
        return resigning === host
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("Your typing speed").font(DesignFont.sans(14.5, .semibold)).foregroundStyle(DesignPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Text(baselineText).font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var controls: some View {
        if model.isCustomBaseline {
            Button("Reset to \(Int(TypingBaselinePreference.defaultWPM))") { model.reset() }
                .buttonStyle(.designSecondary).fixedSize()
                .accessibilityLabel("Reset typing speed to the default of \(Int(TypingBaselinePreference.defaultWPM)) words per minute")
                .accessibilityIdentifier("typing-reset")
        }
        Button(model.isOpen ? "Close" : "Calibrate") { model.isOpen ? model.close() : model.open() }
            .buttonStyle(.designSecondary).fixedSize()
            .accessibilityLabel(model.isOpen ? "Close the typing calibration" : "Open the one minute typing calibration")
            .accessibilityIdentifier("typing-calibrate")
    }

    private var baselineText: String {
        let wpm = Int(model.baseline)
        return model.isCustomBaseline ? "\(wpm) words per minute, from your typing test." : "\(wpm) words per minute, the default."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DesignHairline()
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 8) {
                    label.frame(minWidth: 260, maxWidth: .infinity, alignment: .leading)
                    controls
                }
                VStack(alignment: .leading, spacing: 8) {
                    label.frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 8) { controls }
                }
            }
            .padding(.top, 14)
            .help("Time saved is worked out against this speed.")
            if model.isOpen {
                exercise.padding(.top, 14)
            }
        }
        .onDisappear { model.close() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in model.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            if Self.shouldCancel(onResign: note.object as AnyObject?, host: hostWindow) { model.cancel() }
        }
        .background(HostWindowReader(window: $hostWindow))
        // The field is disabled until the run is armed, so focus it once it has been enabled.
        .onChange(of: model.phase) { _, phase in
            if phase == .ready { DispatchQueue.main.async { fieldFocused = true } }
        }
    }

    private var exercise: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(TypingCalibrationModel.passage)
                .font(DesignFont.sans(DesignFont.body)).foregroundStyle(DesignPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Passage to type: \(TypingCalibrationModel.passage)")
            TextField("Type the passage above", text: typedText, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(3...6)
                .autocorrectionDisabled()
                .focused($fieldFocused)
                .disabled(!model.calibration.isActive)
                .accessibilityLabel("Type the passage above")
                .accessibilityHint("The clock starts on your first key.")
                .accessibilityIdentifier("typing-field")
                .onExitCommand { model.cancel() }
                .onPasteCommand(of: [.text]) { _ in }
            Text(hint).font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink2)
                .fixedSize(horizontal: false, vertical: true)
            readout
            HStack(spacing: 8) { buttons }
            Text("What you type here is not saved.").font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.sideGlyph)
        }
    }

    /// Typing only counts while the field has focus, so the clock can't start from anywhere else.
    private var typedText: Binding<String> {
        Binding(
            get: { model.text },
            set: { if fieldFocused { model.text = $0 } })
    }

    private var hint: String {
        switch model.phase {
        case .idle: "Press Start, then type the passage. The clock starts on your first key and runs for one minute."
        case .ready: "Type in the box. The clock starts on your first key."
        case .running: "Keep typing. Press Stop to score what you have, or Escape to throw the run away."
        case .finished: "Use this result to make it your typing speed, or Retry. Your current speed stays until you do."
        case .tooShort: "Too short to score. Retry and keep going for at least ten seconds."
        case .pasted: "That looked like pasted text, not typing, so there is no result. Retry and type it yourself."
        case .cancelled: "Stopped, with no result. Your current speed is unchanged."
        }
    }

    @ViewBuilder private var readout: some View {
        if let result = model.result {
            let summary = "\(StatsFormat.words(result.roundedWPM)) per minute, \(result.errorCharacters) \(result.errorCharacters == 1 ? "error" : "errors") left in the text"
            VStack(alignment: .leading, spacing: 2) {
                Text("\(result.roundedWPM) WPM").font(DesignFont.serif(DesignFont.display)).foregroundStyle(DesignPalette.ink)
                Text("\(result.errorCharacters) \(result.errorCharacters == 1 ? "error" : "errors") left in the text. Five characters count as a word.")
                    .font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .ignore).accessibilityLabel("Result: \(summary)")
        } else if model.calibration.isActive {
            let seconds = Int(model.remaining.rounded(.up))
            let errors = model.calibration.errorCharacters
            Text("\(seconds) seconds left. \(errors) \(errors == 1 ? "error" : "errors") so far.")
                .font(DesignFont.mono(DesignFont.detail)).foregroundStyle(DesignPalette.ink2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("\(seconds) \(seconds == 1 ? "second" : "seconds") left, \(errors) \(errors == 1 ? "error" : "errors") so far")
        }
    }

    @ViewBuilder private var buttons: some View {
        switch model.phase {
        case .idle, .cancelled, .tooShort, .pasted:
            Button("Start") { model.start() }
                .buttonStyle(.designPrimary).fixedSize()
                .accessibilityLabel("Start the one minute typing test")
                .accessibilityIdentifier("typing-start")
            if model.phase != .idle {
                Button("Retry") {
                    model.retry(); model.start()
                }.buttonStyle(.designSecondary).fixedSize()
                    .accessibilityLabel("Retry the typing test").accessibilityIdentifier("typing-retry")
            }
        case .ready, .running:
            Button("Stop") { model.stop() }.buttonStyle(.designPrimary).fixedSize()
                .disabled({ if case .running = model.phase { false } else { true } }())
                .accessibilityLabel("Stop and score the typing test").accessibilityIdentifier("typing-stop")
            Button("Cancel") { model.cancel() }.buttonStyle(.designSecondary).fixedSize()
                .accessibilityLabel("Cancel the typing test with no result").accessibilityIdentifier("typing-cancel")
        case .finished:
            Button("Use this result") { model.accept() }.buttonStyle(.designPrimary).fixedSize()
                .accessibilityLabel("Use this result as your typing speed").accessibilityIdentifier("typing-accept")
            Button("Retry") {
                model.retry(); model.start()
            }.buttonStyle(.designSecondary).fixedSize()
                .accessibilityLabel("Retry the typing test").accessibilityIdentifier("typing-retry")
        }
    }
}

/// Reports the window that hosts the view it sits behind.
private struct HostWindowReader: NSViewRepresentable {
    @Binding var window: NSWindow?

    func makeNSView(context: Context) -> NSView { WindowProbe { window = $0 } }
    func updateNSView(_ view: NSView, context: Context) {}

    final class WindowProbe: NSView {
        let onWindow: (NSWindow?) -> Void
        init(onWindow: @escaping (NSWindow?) -> Void) {
            self.onWindow = onWindow
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let found = window
            DispatchQueue.main.async { [onWindow] in onWindow(found) }
        }
    }
}
