import AppKit
import SwiftUI

struct ScratchpadView: View {
    static let size = NSSize(width: 520, height: 360)
    static let minimumSize = NSSize(width: 360, height: 240)
    static let note = "This text isn\u{2019}t saved. Dictated takes go to History, and to your script if set."

    let model: ScratchpadModel
    let shortcutName: @MainActor () -> String

    private var reading: DesignReading { DesignReading(enlarged: model.easyReader) }

    static func placeholder(shortcut: String) -> String { "Hold \(shortcut) and speak, or type." }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            DesignPageHeader(title: "Scratchpad", titleSize: 26)
            editor
            HStack(spacing: 8) {
                Button("Copy all", action: model.copyAll).buttonStyle(.designSecondary)
                    .disabled(model.isEmpty).accessibilityIdentifier("scratchpad-copy")
                Button("Clear", action: model.clear).buttonStyle(.designSecondary)
                    .disabled(!model.holdsSomething).accessibilityIdentifier("scratchpad-clear")
                Spacer(minLength: 0)
            }
            Text(Self.note).font(DesignFont.sans(reading.caption)).foregroundStyle(reading.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20).padding(.top, 32).padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DesignPalette.bg)
        .font(DesignFont.sans(reading.body))
        .foregroundStyle(DesignPalette.ink)
        .tint(SettingsTheme.control)
        .environment(\.designReading, reading)
    }

    private var editor: some View {
        ScratchpadEditor(scrollView: model.scrollView)
            .frame(maxWidth: .infinity, minHeight: 40, maxHeight: .infinity)
            // Keeps scrolled lines clear of the card's edge.
            .padding(.vertical, 8)
            .overlay(alignment: .topLeading) {
                if model.isEmpty {
                    // The editor's inset, plus the text container's own side padding.
                    Text(Self.placeholder(shortcut: shortcutName())).foregroundStyle(DesignPalette.ink3)
                        .padding(.leading, 17).padding(.trailing, 12).padding(.top, 12).allowsHitTesting(false)
                }
            }
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(DesignPalette.surface))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DesignPalette.hair2, lineWidth: 1))
    }
}

/// The model's own editor, so its text is still there when the window comes back.
private struct ScratchpadEditor: NSViewRepresentable {
    let scrollView: NSScrollView

    func makeNSView(context: Context) -> NSScrollView { scrollView }
    func updateNSView(_ view: NSScrollView, context: Context) {}
}
