import AppKit
import SwiftUI

@MainActor final class VoiceEditWindow: NSWindowController, NSWindowDelegate {
    let model: VoiceEditCoordinator
    private let maximumContentHeight: CGFloat
    private(set) var flowTask: Task<Void, Never>?

    init(model: VoiceEditCoordinator, maximumContentHeight: CGFloat? = nil) {
        self.model = model
        self.maximumContentHeight = max(260, min(560, maximumContentHeight ?? ((NSScreen.main?.visibleFrame.height ?? 684) - 64)))
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 200),
            styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = model.mode.rawValue
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        super.init(window: panel)
        panel.delegate = self
        panel.contentView = NSHostingView(
            rootView: VoiceEditView(
                model: model, maximumContentHeight: self.maximumContentHeight,
                close: { [weak self] in self?.close() }, resize: { [weak self] in self?.resizeToFitContent() }))
        resizeToFitContent()
        panel.center()
    }

    required init?(coder: NSCoder) { nil }

    /// Opens the panel and starts the flow. The original app keeps activation so Accept can check its exact selection.
    func present(_ mode: VoiceEditMode = .selection) {
        guard !model.phase.isActive else {
            window?.orderFrontRegardless()
            return
        }
        flowTask?.cancel()
        window?.title = mode.rawValue
        window?.orderFrontRegardless()
        flowTask = Task { [weak self] in
            guard let self else { return }
            guard !Task.isCancelled else { return }
            await model.begin(mode)
            resizeToFitContent()
        }
    }

    func windowWillClose(_ notification: Notification) {
        flowTask?.cancel()
        flowTask = nil
        Task { [model] in await model.cancel() }
    }

    private func resizeToFitContent() {
        guard let window, let content = window.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let fitting = content.fittingSize
        window.setContentSize(NSSize(width: fitting.width, height: min(maximumContentHeight, fitting.height)))
    }
}

struct VoiceEditView: View {
    var model: VoiceEditCoordinator
    var maximumContentHeight: CGFloat
    var close: () -> Void
    var resize: () -> Void
    private static let bodySize: CGFloat = 13

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            content
        }
        .padding(.horizontal, 24).padding(.vertical, 20).frame(width: 480)
        .background(DesignPalette.bg)
        .onChange(of: model.phase) { resize() }
        .onChange(of: model.replacement) { resize() }
        .onExitCommand(perform: cancel)
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .idle, .readingSelection:
            status(model.mode == .selection ? "Reading the selection." : "Checking the text field.", detail: nil)
            buttons(cancelTitle: "Cancel")
        case .recording:
            if model.micLive {
                switch model.mode {
                case .selection:
                    status("Listening. Say how to change the selected text.", detail: "For example, make it shorter or rephrase it more formally.")
                case .lastTake:
                    status("Listening. Say how to change your last take.", detail: "For example, make it shorter.")
                case .draft:
                    status("Listening. Describe what to write.", detail: "For example, draft a note asking Priya to move the meeting to Friday.")
                }
            } else {
                status("Starting the microphone.", detail: nil)
            }
            buttons(cancelTitle: "Cancel") {
                Button("Done") { Task { await model.stopRecording() } }.buttonStyle(.designPrimary)
                    .disabled(!model.micLive)
                    .accessibilityLabel("Done speaking").accessibilityIdentifier("voice-edit-done")
            }
        case .transcribing:
            status("Transcribing your instruction.", detail: nil)
            buttons(cancelTitle: "Cancel")
        case .generating:
            status(model.mode == .draft ? "Drafting on this Mac." : "Editing on this Mac.", detail: "The first edit can take a minute while the model loads.")
            buttons(cancelTitle: "Cancel")
        case .preview:
            preview
        case let .ended(outcome):
            ended(outcome)
        }
    }

    private func status(_ title: String, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(DesignFont.sans(Self.bodySize, .medium)).foregroundStyle(DesignPalette.ink)
            if let detail { Text(detail).font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink2) }
        }
        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine).accessibilityAddTraits(.updatesFrequently)
        .accessibilityIdentifier("voice-edit-status")
    }

    @ViewBuilder private var preview: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("You said").designEyebrow()
            Text(model.instruction).font(DesignFont.sans(Self.bodySize)).foregroundStyle(DesignPalette.ink)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Instruction: \(model.instruction)").accessibilityIdentifier("voice-edit-instruction")
        }
        VStack(alignment: .leading, spacing: 4) {
            Text(model.mode == .draft ? "Draft" : "Replacement").designEyebrow()
            ScrollView {
                Text(model.replacement).font(DesignFont.sans(Self.bodySize)).foregroundStyle(DesignPalette.ink)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8).padding(.vertical, 6)
            }
            .frame(height: replacementHeight)
            .background(DesignPalette.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignPalette.hair, lineWidth: 1))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(model.mode == .draft ? "Draft text" : "Replacement text").accessibilityValue(model.replacement)
            .accessibilityIdentifier("voice-edit-replacement")
        }
        Text(model.mode == .draft ? "Nothing is inserted until you accept." : "Nothing changes until you accept. The original stays if you cancel.")
            .font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink2)
        buttons(cancelTitle: "Cancel") {
            Button("Accept", action: model.accept).buttonStyle(.designPrimary)
                .keyboardShortcut(.defaultAction).disabled(!model.canAccept)
                .accessibilityIdentifier("voice-edit-accept")
        }
    }

    private func endMessage(_ outcome: VoiceEditEnd) -> String {
        if model.mode != .selection, outcome == .stale { return "The text field changed. Nothing was written. Check the field and try again." }
        if model.mode == .draft, outcome == .accepted { return "Draft sent to the app. Press Command-Z there to undo." }
        return outcome.message
    }

    private func outcomeTone(_ outcome: VoiceEditEnd) -> Color {
        switch outcome {
        case .accepted: DesignPalette.accentMark
        case .refused(.modelUnavailable), .refused(.captureTimedOut), .recordingFailed, .speechNotReady,
            .timedOut, .modelUnavailable, .modelFailed, .stale:
            DesignPalette.danger
        case .engineRefused(.emptySelection), .engineRefused(.emptyInstruction), .engineRefused(.unchanged),
            .refused, .noInstruction:
            DesignPalette.warningText
        case .engineRefused:
            DesignPalette.danger
        }
    }

    @ViewBuilder private func ended(_ outcome: VoiceEditEnd) -> some View {
        let tone = outcomeTone(outcome)
        Text(endMessage(outcome))
            .font(DesignFont.sans(DesignFont.detail, .medium)).foregroundStyle(outcome.isFailure ? tone : DesignPalette.ink)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 10)
            .background(
                tone.opacity(0.10),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(tone.opacity(0.55), lineWidth: 1)
            )
            .accessibilityElement(children: .combine).accessibilityIdentifier("voice-edit-ended")
        HStack {
            Spacer(minLength: 0)
            Button("Close", action: close).buttonStyle(.designPrimary).keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("voice-edit-close")
        }
    }

    private func buttons<Extra: View>(cancelTitle: String, @ViewBuilder extra: () -> Extra) -> some View {
        HStack(spacing: 8) {
            Button(cancelTitle, action: cancel).buttonStyle(.designSecondary)
                .keyboardShortcut(.cancelAction).accessibilityIdentifier("voice-edit-cancel")
            Spacer(minLength: 0)
            extra()
        }.padding(.top, 2)
    }

    private func buttons(cancelTitle: String) -> some View { buttons(cancelTitle: cancelTitle) { EmptyView() } }

    private func cancel() {
        Task {
            await model.cancel()
            close()
        }
    }

    private var replacementHeight: CGFloat {
        let bounds = NSAttributedString(
            string: model.replacement + " ", attributes: [.font: NSFont.systemFont(ofSize: Self.bodySize)]
        ).boundingRect(
            with: NSSize(width: 432, height: CGFloat.greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading])
        return min(max(44, (maximumContentHeight - 220)), max(44, ceil(bounds.height) + 20))
    }
}
