import AppKit
import SwiftUI

extension PillSize {
    /// The size the preview draws: Automatic previews as Standard, because the preview cannot know which screen the pill lands on.
    var previewTitle: String { self == .automatic ? PillSize.standard.title : title }
}

extension PillSkinKind {
    /// The tiles the picker shows. Glass is Classic on the system material, so it is a switch on Classic, not a tile.
    static let pickerKinds: [PillSkinKind] = [.classic, .matrix, .minimal, .hifi, .notch]

    /// The tile a stored skin belongs to; a saved `glass` loads as Classic with Glass on.
    var pickerKind: PillSkinKind { self == .glass ? .classic : self }

    /// Classic and Glass share one set of settings, and Glass is the one with its own switch.
    var hasGlassSwitch: Bool { self == .classic || self == .glass }

    /// Whether the delivery cards and pill messages draw with the user's text font. Hi-Fi keeps its own bitmap type, so the
    /// font rows are hidden for it. Matrix draws its pill messages in the text font, and Minimal's pill uses the system font but
    /// its delivery cards still use the text font, so both keep the rows.
    var usesTextFont: Bool { self != .hifi }

    /// Hi-Fi is the only style with a readout colour.
    var hasReadoutColour: Bool { self == .hifi }

    /// What the Text font row says it applies to.
    var textFontDetail: String {
        self == .minimal ? "Used by the delivery cards." : "Used by the pill\u{2019}s messages and the delivery cards."
    }
}

extension SettingsView {
    var appearance: some View {
        VStack(alignment: .leading, spacing: 14) {
            appearancePreview
            VStack(alignment: .leading, spacing: 8) {
                AppearanceStylePicker(
                    selection: model.skin, readout: model.readoutColour, wallpaper: model.previewWallpaper, size: model.pillSize
                ) { kind in
                    // Choosing Classic while Glass is on keeps Glass: that is the same tile.
                    if kind == .classic, model.skin == .glass { return }
                    model.setSkin(kind)
                }
                appearanceCaption
            }
            VStack(alignment: .leading, spacing: 0) {
                Group(subviews: appearanceRows) { rows in
                    ForEach(rows.indices, id: \.self) { index in
                        if index > 0 { DesignHairline() }
                        rows[index]
                    }
                }
            }
            .environment(\.pageRowInset, 0)
            if !model.skin.usesTextFont {
                PageNote("Hi-Fi uses its own bitmap type, so font settings are hidden.")
            } else if model.fontOverrides.enabled {
                PageNote("Turning overrides off keeps your choices.")
            }
        }
    }

    @ViewBuilder private var appearanceRows: some View {
        if model.skin.hasGlassSwitch {
            PageRow(title: "Glass", detail: "Solid when Reduce Transparency is on.") {
                Toggle("Glass", isOn: Binding(get: { model.skin == .glass }, set: { model.setSkin($0 ? .glass : .classic) }))
                    .labelsHidden().toggleStyle(.designSwitch).accessibilityIdentifier("settings-pill-glass")
            }
        }
        let notch = model.skin == .notch
        PageRow(title: "Pill size", detail: notch ? "Not used by the Notch style, which matches your notch." : "Automatic picks Large on wide screens.") {
            DesignSegmented(
                title: "Pill size", selection: Binding(get: { model.pillSize }, set: { model.setPillSize($0) }),
                choices: PillSize.allCases.map { DesignChoice($0.title, $0) }, large: true
            )
            .disabled(notch)
            .accessibilityIdentifier("settings-pill-size")
        }
        PageRow(title: "Pill position", detail: notch ? "Top (set by the Notch style)." : "Applies the next time the pill shows.") {
            DesignSegmented(
                title: "Pill position",
                selection: Binding(get: { notch ? .top : model.pillPosition }, set: { model.setPillPosition($0) }),
                choices: PillPosition.allCases.map { DesignChoice($0.title, $0) }, large: true
            )
            .disabled(notch)
            .accessibilityIdentifier("settings-pill-position")
        }
        if model.skin.hasReadoutColour {
            PageRow(title: "Readout color", detail: "The meter, timer and message text on the chassis.") {
                DesignSegmented(
                    title: "Readout color", selection: Binding(get: { model.readoutColour }, set: { model.setReadoutColour($0) }),
                    choices: PillReadoutColour.allCases.map {
                        DesignChoice($0.title, $0, dot: Color(cgColor: PillLayout.color(hex: $0.swatchHex)))
                    }, large: true
                )
                .accessibilityIdentifier("settings-readout-colour")
            }
        }
        if model.skin.usesTextFont {
            textFontRow
            FontOverridesSection(model: model).rows
        }
    }

    /// The font sample sits under this row while a font other than the default is picked and nothing is overridden.
    private var textFontRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            textFontControls
            if !model.fontOverrides.enabled, model.font != .systema { FontSample(model: model) }
        }
    }

    private var textFontControls: some View {
        let standard = TextFontChoice.standard.map { DesignChoice($0.title, $0.title) }
        var choices = standard
        if case .custom = model.font { choices.append(DesignChoice(model.font.title, model.font.title)) }
        return PageRow(title: model.fontOverrides.enabled ? "Base text font" : "Text font", detail: model.skin.textFontDetail) {
            DesignPopup(
                title: "Text font",
                selection: Binding(
                    get: { model.font.title },
                    set: { name in
                        if let font = TextFontChoice.standard.first(where: { $0.title == name }) { model.setFont(font) }
                    }), choices: choices, width: 150, maxWidth: 240, large: true
            ).accessibilityIdentifier("settings-text-font")
            Button("Choose font…", action: actions.chooseFont).buttonStyle(HomeQuietButtonStyle())
                .accessibilityLabel("Choose a font").accessibilityIdentifier("settings-choose-font")
        }
    }
}

extension SettingsView {
    /// The dark backing behind the preview's labels, enough for white text over the lightest part of either swatch.
    static let previewBacking = Color.black.opacity(0.65)

    /// The live pill over a wallpaper swatch, with the swatch picker and the style's name.
    var appearancePreview: some View {
        let notch = model.skin == .notch
        return GeometryReader { proxy in
            ZStack(alignment: .bottom) {
                PillPreviewStageView(
                    kind: model.skin, size: model.pillSize, readout: model.readoutColour, wallpaper: model.previewWallpaper,
                    onStatus: { status in DispatchQueue.main.async { if model.previewStatus != status { model.previewStatus = status } } }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                previewLabel(
                    notch
                        ? "\(model.skin.title), live preview"
                        : "\(model.skin.title), live preview, \(model.pillSize.previewTitle) size"
                )
                .padding(.bottom, 8).accessibilityHidden(true)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .overlay(alignment: .topTrailing) { wallpaperPicker.padding(10) }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .preference(key: PreviewWidthKey.self, value: proxy.size.width)
        }
        .frame(height: 180)
        .onPreferenceChange(PreviewWidthKey.self) { previewWidth = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(model.skin.title) floating pill preview")
    }

    func previewLabel(_ text: String) -> some View {
        Text(text).font(DesignFont.sans(12.5)).foregroundStyle(Color.white)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 5).fill(Self.previewBacking))
    }

    /// What the preview can't say for itself, under the tiles. Every style keeps the room of the longest lines, so picking a
    /// tile or turning on Glass moves nothing on the page.
    private var appearanceCaption: some View {
        let scale = PreviewFit.scale(availableWidth: previewWidth)
        let notch = model.skin == .notch
        return ZStack(alignment: .topLeading) {
            // Never seen or read: they only hold the room.
            ZStack(alignment: .topLeading) {
                PageNote(PreviewFit.notchCaption(scale: scale))
                VStack(alignment: .leading, spacing: 6) {
                    if scale < 0.995 { PageNote(PreviewFit.caption(size: .automatic, scale: scale)) }
                    PageNote("Glass \u{00B7} solid: material unavailable")
                }
            }
            .hidden()
            VStack(alignment: .leading, spacing: 6) {
                // The stage already names the style and size; these say what it can't.
                if notch || scale < 0.995 {
                    PageNote(notch ? PreviewFit.notchCaption(scale: scale) : PreviewFit.caption(size: model.pillSize, scale: scale))
                        .accessibilityIdentifier("settings-pill-size-caption")
                }
                if let line = GlassPreviewCaption.text(model.previewStatus) { PageNote(line).accessibilityIdentifier("settings-glass-caption") }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Light and Dark buttons on a dark backing, so they read over either swatch.
    var wallpaperPicker: some View {
        HStack(spacing: 2) {
            ForEach(PreviewWallpaper.allCases) { wallpaper in
                let selected = wallpaper == model.previewWallpaper
                Button {
                    model.previewWallpaper = wallpaper
                } label: {
                    Text(wallpaper.title).font(DesignFont.sans(13)).fixedSize().foregroundStyle(Color.white)
                        .padding(.horizontal, 10).frame(minHeight: 24)
                        .background { if selected { RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.22)) } }
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(wallpaper.title) preview background").accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2).background(RoundedRectangle(cornerRadius: 8).fill(Self.previewBacking))
        .accessibilityElement(children: .contain).accessibilityLabel("Preview background")
        .accessibilityIdentifier("settings-preview-wallpaper")
    }
}

private struct PreviewWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

@MainActor enum SettingsPillImage {
    /// A settled still of the pill on the preview canvas, for a window that is not on screen, where a live skin never
    /// finishes its entrance. `.automatic` previews as Standard: the preview cannot know which screen the pill will land on.
    static func make(
        skin: PillSkinKind, size: PillSize, readout: PillReadoutColour = .default, wallpaper: PreviewWallpaper = .dark,
        glassEnvironment: GlassPillEnvironment = .system, pauseButton: Bool = false
    ) -> NSImage? {
        let canvas = PreviewFit.canvas
        let scale = skin.scale(for: size, visibleWidth: 0)
        let height = skin.pillHeight * scale.factor + 2 * PillGeometry.verticalMargin
        let frame = NSRect(x: 0, y: 0, width: canvas.width, height: height)
        guard let view = try? PillSkinFactory.make(skin, frame: frame, scale: scale, readout: readout, glassEnvironment: glassEnvironment) else { return nil }
        view.appearance = wallpaper.appearance
        view.appear(reduceMotion: true)
        view.showRecording(locked: false)
        view.showFractions(PreviewLevel.still)
        view.setElapsed(0)
        guard
            let context = CGContext(
                data: nil, width: Int(canvas.width * 2), height: Int(height * 2), bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.scaleBy(x: 2, y: 2)
        let shift = pauseButton ? PreviewPauseButton.shift(kind: skin, scale: scale) : 0
        context.translateBy(x: -shift, y: 0)
        view.renderOffscreen(in: context)
        if pauseButton {
            let button = PreviewPauseButton.make()
            button.frame = PillPauseButton.frame(beside: view.bodyFrame, scale: scale.factor)
            context.translateBy(x: button.frame.minX, y: button.frame.minY)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            button.draw(button.bounds)
            NSGraphicsContext.restoreGraphicsState()
        }
        guard let image = context.makeImage() else { return nil }
        return NSImage(cgImage: image, size: frame.size)
    }
}
