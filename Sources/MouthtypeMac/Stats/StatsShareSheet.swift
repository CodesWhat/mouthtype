import AppKit
import MouthtypeCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Saving the stats picture to a file the user picks. Nothing is rendered until Save is pressed.
@MainActor @Observable final class StatsPictureModel: Identifiable {
    static let fileName = "Mouthtype stats.png"
    static let renderFailure = "Couldn’t make the picture."

    let content: StatsShareContent
    private(set) var error: String?
    /// True while the panel is open or the file is being written.
    private(set) var isSaving = false
    /// The preview's own window, which the panel belongs to.
    @ObservationIgnored weak var window: NSWindow?
    /// The renderer, save panel and writer. Replaceable so a test shows no panel and can hold or fail either step.
    /// The panel answers with nil when cancelled, and returns how to close it.
    @ObservationIgnored var render: @MainActor (StatsShareContent) -> Data? = { StatsShareCard.png($0) }
    @ObservationIgnored var choose: @MainActor (NSWindow?, @escaping (URL?) -> Void) -> @MainActor () -> Void = {
        StatsPictureModel.savePanel(on: $0, answer: $1)
    }
    @ObservationIgnored var write: @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    /// The write in progress or last finished, so a test can wait for it.
    @ObservationIgnored private(set) var writing: Task<Void, Never>?
    @ObservationIgnored private var closePanel: (@MainActor () -> Void)?
    /// Goes up each time the preview goes away, so whatever it asked for before is ignored.
    @ObservationIgnored private var closes = 0

    init(content: StatsShareContent) { self.content = content }

    /// `saved` runs once the file is written and the preview is still there. A second call while saving does nothing.
    func save(saved: @escaping () -> Void) {
        guard !isSaving else { return }
        error = nil
        guard let data = render(content) else {
            error = Self.renderFailure
            return
        }
        isSaving = true
        let asked = closes
        closePanel = choose(window) { url in
            guard asked == self.closes else { return }
            self.closePanel = nil
            guard let url else {
                self.isSaving = false
                return
            }
            self.finish(data, to: url, asked: asked, saved: saved)
        }
    }

    /// The preview went away: close its panel. A write already running finishes without reporting back.
    func close() {
        closes += 1
        isSaving = false
        closePanel?()
        closePanel = nil
    }

    private func finish(_ data: Data, to url: URL, asked: Int, saved: @escaping () -> Void) {
        let write = write
        writing = Task {
            var failure: String?
            do {
                try await OffPool.run { try write(data, url) }
            } catch {
                failure = "Couldn’t save the picture: \(error.localizedDescription)"
            }
            guard asked == closes else { return }
            isSaving = false
            error = failure
            if failure == nil { saved() }
        }
    }

    private static func savePanel(on window: NSWindow?, answer: @escaping (URL?) -> Void) -> @MainActor () -> Void {
        guard let window else {
            answer(nil)
            return {}
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = fileName
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            answer(response == .OK ? panel.url : nil)
        }
        panel.beginSheetModal(for: window, completionHandler: handle)
        return { if panel.isVisible { panel.cancel(nil) } }
    }
}

/// Reports the window a view is in.
private struct WindowReader: NSViewRepresentable {
    let found: (NSWindow?) -> Void

    final class Reader: NSView {
        var found: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            found?(window)
        }
    }

    func makeNSView(context: Context) -> Reader {
        let view = Reader()
        view.found = found
        return view
    }

    func updateNSView(_ view: Reader, context: Context) {
        view.found = found
    }
}

/// The quiet button in the Stats footer, and the sheet it opens.
struct StatsPictureButton: View {
    let report: StatsReport
    @State private var picture: StatsPictureModel?

    var body: some View {
        Button("Save picture\u{2026}") { picture = StatsPictureModel(content: StatsShareContent(report: report)) }
            .buttonStyle(.designSecondary).fixedSize()
            .accessibilityIdentifier("stats-save-picture")
            .sheet(item: $picture) { StatsPictureSheet(model: $0) }
    }
}

/// A preview of the picture, Save and Cancel.
struct StatsPictureSheet: View {
    let model: StatsPictureModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Save a picture of your stats").font(DesignFont.serif(DesignFont.display)).foregroundStyle(DesignPalette.ink)
                .accessibilityAddTraits(.isHeader)
            StatsShareCard(content: model.content)
                .overlay { Rectangle().strokeBorder(DesignPalette.hair, lineWidth: 1) }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(model.content.spoken())
                .accessibilityAddTraits(.isImage)
            if let error = model.error {
                Text(error).font(DesignFont.sans(DesignFont.detail)).foregroundStyle(DesignPalette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(.designSecondary).keyboardShortcut(.cancelAction).fixedSize()
                Button("Save\u{2026}") { model.save { dismiss() } }.buttonStyle(.designPrimary).keyboardShortcut(.defaultAction)
                    .disabled(model.isSaving).fixedSize().accessibilityIdentifier("stats-picture-save")
            }
        }
        .padding(24).frame(width: StatsShareCard.size.width + 48).background(DesignPalette.bg)
        .background(WindowReader { model.window = $0 })
        .onDisappear { model.close() }
    }
}
