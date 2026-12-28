import AppKit
import MouthtypeTestSupport
import SwiftUI
import Testing
@testable import MouthtypeMac

@MainActor @Suite(.serialized) struct AppearancePageTests {
    private func makeModel(skin: PillSkinKind, overrides: Bool = false) -> (SettingsModel, UserDefaults) {
        let defaults = TestDefaults.make("AppearancePageTests")
        PillSkinPreference.set(skin, in: defaults)
        FontRegistry.registerBundledFonts()
        let model = SettingsModel(defaults: defaults)
        model.page = .appearance
        if overrides { model.setFontOverridesEnabled(true) }
        return (model, defaults)
    }

    @Test func fontRowsApplyToEveryStyleExceptHiFi() {
        for skin in PillSkinKind.allCases {
            #expect(skin.usesTextFont == (skin != .hifi), "text font for \(skin)")
            #expect(skin.hasReadoutColour == (skin == .hifi), "readout colour for \(skin)")
        }
        #expect(PillSkinKind.minimal.textFontDetail == "Used by the delivery cards.")
        #expect(PillSkinKind.classic.textFontDetail.contains("pill"))
    }

    @Test func selectingATileChangesTheSavedStyle() {
        let (model, defaults) = makeModel(skin: .classic)
        var picked: PillSkinKind?
        let picker = AppearanceStylePicker(selection: model.skin, onSelect: { picked = $0 })
        picker.onSelect(.matrix)
        model.setSkin(picked ?? .classic)
        #expect(PillSkinPreference.current(defaults) == .matrix)
    }

    @Test func previewSizeNamesAutomaticAsStandard() {
        #expect(PillSize.automatic.previewTitle == "Standard")
        #expect(PillSize.small.previewTitle == "Small")
        #expect(PillSize.standard.previewTitle == "Standard")
        #expect(PillSize.large.previewTitle == "Large")
    }

    @Test func rendersEveryStyleInLightAndDarkWithOverrides() throws {
        for skin in PillSkinKind.allCases {
            for dark in [false, true] {
                let (model, _) = makeModel(skin: skin, overrides: skin != .hifi)
                model.setFontFamily("Menlo", for: .heading)
                let bitmap = try SettingsRender.render(model: model, actions: SettingsActions(), dark: dark, size: NSSize(width: 900, height: 900))
                #expect(bitmap.pixelsWide >= 900)
                try SettingsRender.save(bitmap, name: "appearance-redesign-\(skin.rawValue)-\(dark ? "dark" : "light")")
            }
        }
    }

    @Test func glassIsASwitchOnClassicNotATile() {
        #expect(PillSkinKind.pickerKinds == [.classic, .matrix, .minimal, .hifi, .notch])
        #expect(PillSkinKind.glass.pickerKind == .classic && PillSkinKind.classic.pickerKind == .classic)
        for skin in PillSkinKind.allCases { #expect(skin.hasGlassSwitch == (skin == .classic || skin == .glass), "glass switch for \(skin)") }
    }

    @Test func aSavedGlassSkinLoadsAsClassicWithGlassOn() {
        let (model, defaults) = makeModel(skin: .glass)
        // The stored value is untouched, so the live pill, the menu and the cards still read `glass`.
        #expect(model.skin == .glass && defaults.string(forKey: "pillSkin") == "glass")
        #expect(model.skin.pickerKind == .classic && model.skin.hasGlassSwitch)
        model.setSkin(.classic)
        #expect(PillSkinPreference.current(defaults) == .classic)
        model.setSkin(.glass)
        #expect(PillSkinPreference.current(defaults) == .glass)
    }

    @Test func tilesShowTheRealPillOnTheSwatch() throws {
        FontRegistry.registerBundledFonts()
        for skin in PillSkinKind.allCases {
            for wallpaper in PreviewWallpaper.allCases {
                let image = try #require(PillTileImage.image(skin: skin, readout: .amber, wallpaper: wallpaper), "\(skin) on \(wallpaper)")
                // Trimmed to the pill, so it is wider than tall and no larger than the preview canvas.
                #expect(image.size.width > image.size.height && image.size.width < PreviewFit.canvas.width)
            }
        }
    }

    @Test func tilesAreDrawnAtThePickedPillSize() throws {
        FontRegistry.registerBundledFonts()
        let small = try #require(PillTileImage.image(skin: .classic, readout: .amber, wallpaper: .dark, size: .small))
        let large = try #require(PillTileImage.image(skin: .classic, readout: .amber, wallpaper: .dark, size: .large))
        #expect(large.size.width > small.size.width)
    }

    @Test func thePreviewCentresThePillWithItsPauseButtonAndTheNotchAlone() throws {
        _ = NSApplication.shared
        for kind in PillSkinKind.allCases {
            for size in [PillSize.small, .standard, .large] {
                let stage = PillPreviewStage(frame: NSRect(x: 0, y: 0, width: 612, height: 180))
                let shown = PillPreviewStage.windowOnscreen
                let motion = PillPreviewStage.reduceMotion
                PillPreviewStage.windowOnscreen = { _ in true }
                PillPreviewStage.reduceMotion = { false }
                defer { PillPreviewStage.windowOnscreen = shown; PillPreviewStage.reduceMotion = motion; stage.shutDown() }
                stage.configure(kind: kind, scale: kind.scale(for: size, visibleWidth: 0), readout: .amber, wallpaper: .dark)
                stage.pageVisible = true
                let skin = try #require(stage.skin)
                let button = stage.pauseButton
                let body = skin.bodyFrame.offsetBy(dx: skin.frame.minX, dy: skin.frame.minY)
                #expect(!button.isHidden && !button.isAccessibilityElement(), "\(kind) \(size)")
                #expect(button.frame.minX > body.maxX && button.frame.maxX <= PreviewFit.canvas.width, "\(kind) \(size)")
                // The Notch hangs from the centre of a real screen, so it stays there and the button sits beside it.
                let middle = kind == .notch ? body.midX : (body.minX + button.frame.maxX) / 2
                #expect(abs(middle - PreviewFit.canvas.width / 2) <= 1, "\(kind) \(size) \(body) \(button.frame)")
                #expect(stage.hitTest(CGPoint(x: button.frame.midX, y: button.frame.midY)) == nil)
            }
        }
    }

    @Test func theDarkThumbnailBackgroundIsNavyAtTheTopLikeThePreview() throws {
        let image = try #require(PreviewSwatch.miniature(.dark))
        let pixel = try #require(NSBitmapImageRep(cgImage: image).colorAt(x: image.width / 2, y: 2))
        #expect(pixel.blueComponent > pixel.redComponent + 0.08)
    }
}
