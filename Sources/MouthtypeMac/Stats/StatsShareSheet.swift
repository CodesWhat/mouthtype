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
    /// The renderer, save panel and writer. Replaceable so a test shows no panel and can make either step fail.
    @ObservationIgnored var render: @MainActor (StatsShareContent) -> Data? = { StatsShareCard.png($0) }
    @ObservationIgnored var choose: @MainActor (@escaping (URL) -> Void) -> Void = { StatsPictureModel.savePanel($0) }
    @ObservationIgnored var write: (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }

    init(content: StatsShareContent) { self.content = content }

    /// `saved` runs once the file is written. A cancelled panel does nothing.
    func save(saved: @escaping () -> Void) {
        error = nil
        guard let data = render(content) else {
            error = Self.renderFailure
            return
        }
        choose { url in
            do {
                try self.write(data, url)
                saved()
            } catch {
                self.error = "Couldn’t save the picture: \(error.localizedDescription)"
            }
        }
    }

    private static func savePanel(_ chosen: @escaping (URL) -> Void) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = fileName
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            chosen(url)
        }
        // The picture sheet is open on the window, so the panel goes on top of it.
        var window: NSWindow? = SettingsNSWindow.existing
        while let sheet = window?.attachedSheet { window = sheet }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: handle)
        } else {
            panel.begin(completionHandler: handle)
        }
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
                    .fixedSize().accessibilityIdentifier("stats-picture-save")
            }
        }
        .padding(24).frame(width: StatsShareCard.size.width + 48).background(DesignPalette.bg)
    }
}
