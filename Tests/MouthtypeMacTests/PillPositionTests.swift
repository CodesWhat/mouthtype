import AppKit
import Testing
@testable import MouthtypeMac

@Suite struct PillPositionPreferenceTests {
    private func defaults() -> UserDefaults { UserDefaults(suiteName: "pill-position-\(UUID().uuidString)")! }

    @Test func bottomIsTheDefaultAndChoicesPersist() {
        let defaults = defaults()
        #expect(PillPositionPreference.current(defaults) == .bottom)
        PillPositionPreference.set(.top, in: defaults)
        #expect(PillPositionPreference.current(defaults) == .top)
        #expect(defaults.string(forKey: "pillPosition") == "top")
        PillPositionPreference.set(.bottom, in: defaults)
        #expect(defaults.string(forKey: "pillPosition") == "bottom")
    }

    @Test func anUnknownStoredValueFallsBackToBottom() {
        let defaults = defaults()
        defaults.set("sideways", forKey: "pillPosition")
        #expect(PillPositionPreference.current(defaults) == .bottom)
        #expect(PillPosition.allCases == [.bottom, .top])
        #expect(PillPosition.allCases.map(\.rawValue) == ["bottom", "top"])
        #expect(PillPosition.bottom.anchor == .bottom && PillPosition.top.anchor == .top)
    }
}

@Suite struct PillPositionPlacementTests {
    /// A notched laptop: the menu bar takes the top 38 points of the frame and the Dock the bottom 70.
    private let main = PillPlacement.Screen(
        frame: CGRect(x: 0, y: 0, width: 1600, height: 1000), visibleFrame: CGRect(x: 0, y: 70, width: 1600, height: 892)
    )
    /// A second display to the right and lower, with its own menu bar.
    private let side = PillPlacement.Screen(
        frame: CGRect(x: 1600, y: -200, width: 1920, height: 1080), visibleFrame: CGRect(x: 1600, y: -200, width: 1920, height: 1055)
    )
    private let size = CGSize(width: 360, height: 40)

    @Test func topSitsUnderTheMenuBarOfThePointersScreen() {
        let origin = PillPlacement.origin(
            pointer: CGPoint(x: 100, y: 500), screens: [main, side], panelSize: size, pillPadding: 6, position: .top
        )
        // visible.maxY is 962, so the pill's top edge is 12 below it and the panel's 6 points of margin sit above that.
        #expect(origin == CGPoint(x: 800 - 180, y: 962 - 12 - 40 + 6))
        let panelTop = (origin?.y ?? 0) + size.height
        #expect(panelTop - 6 == 962 - PillPlacement.topInset)
    }

    @Test func topOnASecondScreenWithANonzeroOriginUsesThatScreensVisibleFrame() {
        let origin = PillPlacement.origin(
            pointer: CGPoint(x: 2000, y: 0), screens: [main, side], panelSize: size, pillPadding: 6, position: .top
        )
        #expect(origin == CGPoint(x: 2560 - 180, y: 855 - 12 - 40 + 6))
    }

    @Test func topFallsBackToTheFirstScreenForAPointerOffEveryScreen() {
        let origin = PillPlacement.origin(
            pointer: CGPoint(x: -500, y: 5000), screens: [main, side], panelSize: size, pillPadding: 6, position: .top
        )
        #expect(origin == CGPoint(x: 620, y: 962 - 12 - 40 + 6))
    }

    @Test func noScreensGivesNoOriginAtEitherEdge() {
        for position in PillPosition.allCases {
            #expect(PillPlacement.origin(pointer: .zero, screens: [], panelSize: size, pillPadding: 6, position: position) == nil)
        }
    }

    @Test func bottomIsExactlyWhatItWas() {
        let explicit = PillPlacement.origin(
            pointer: CGPoint(x: 100, y: 500), screens: [main, side], panelSize: size, pillPadding: 6, position: .bottom
        )
        let implicit = PillPlacement.origin(pointer: CGPoint(x: 100, y: 500), screens: [main, side], panelSize: size, pillPadding: 6)
        #expect(explicit == implicit)
        #expect(explicit == CGPoint(x: 800 - 180, y: 70 + 12 - 6))
    }

    @Test func theTopMarginMatchesTheBottomMargin() {
        #expect(PillPlacement.topInset == PillPlacement.bottomInset)
    }
}

@MainActor
@Suite struct PillPositionLayoutTests {
    typealias C = ClassicPillLayout
    typealias M = MatrixPillLayout

    private let bounds = CGSize(width: 368, height: 200)

    @Test func theTopCapsuleHangsFromTheTopMargin() {
        for scale in [CGFloat(1), 2] {
            let bottom = C.capsuleFrame(width: 56, bounds: bounds, bottomMargin: 20, scale: scale, anchor: .bottom)
            let top = C.capsuleFrame(width: 56, bounds: bounds, bottomMargin: 20, scale: scale, anchor: .top)
            #expect(bottom.minY == 20)
            #expect(bounds.height - top.maxY == bottom.minY)
            #expect(top.minX == bottom.minX && top.size == bottom.size)
        }
    }

    @Test func aTallerMessageCapsuleGrowsUpFromTheBottomAndDownFromTheTop() {
        for height in [CGFloat(28), 44, 90] {
            let bottom = C.capsuleFrame(width: 200, height: height, bounds: bounds, bottomMargin: 20, scale: 2, anchor: .bottom)
            let top = C.capsuleFrame(width: 200, height: height, bounds: bounds, bottomMargin: 20, scale: 2, anchor: .top)
            #expect(bottom.minY == 20 && bottom.maxY == 20 + height)
            #expect(top.maxY == bounds.height - 20 && top.minY == bounds.height - 20 - height)
        }
    }

    @Test func theMatrixCapsuleAnchorsTheSameWay() {
        for height in [CGFloat(30), 60] {
            let bottom = M.capsuleFrame(width: 120, height: height, bounds: bounds, bottomMargin: 20, scale: 2)
            let top = M.capsuleFrame(width: 120, height: height, bounds: bounds, bottomMargin: 20, scale: 2, anchor: .top)
            #expect(bottom.minY == 20)
            #expect(bounds.height - top.maxY == 20)
            #expect(top.minX == bottom.minX)
        }
    }

    @Test func appearTravelStartsOnTheSideOfTheEdgeThePillSitsOn() {
        #expect(PillAnchor.bottom.travelSign == 1)
        #expect(PillAnchor.top.travelSign == -1)
    }

    @Test func theGlassSampleRegionFollowsTheAnchor() {
        let panel = PillGeometry.panelSize(for: .standard)
        let bottom = GlassPillView.heldBodyRegion(bounds: panel, size: .standard, backing: 2)
        let top = GlassPillView.heldBodyRegion(bounds: panel, size: .standard, backing: 2, anchor: .top)
        #expect(bottom.minY == PillGeometry.verticalMargin)
        #expect(panel.height - top.maxY == PillGeometry.verticalMargin)
        #expect(top.size == bottom.size)
    }

    @Test func theHeldRegionSitsUnderTheMenuBarAtTheTop() {
        let frame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let visible = CGRect(x: 0, y: 70, width: 1512, height: 880)
        let bottom = GlassBackdropCache.heldRegion(frame: frame, visibleFrame: visible, backing: 2, size: .standard)
        let top = GlassBackdropCache.heldRegion(frame: frame, visibleFrame: visible, backing: 2, size: .standard, position: .top)
        #expect(bottom.minY == visible.minY + PillPlacement.bottomInset)
        #expect(top.maxY == visible.maxY - PillPlacement.topInset)
        #expect(top.midX == bottom.midX)
    }
}

@Suite struct PillPositionCardLayoutTests {
    private let visible = CGRect(x: 0, y: 70, width: 1600, height: 892)
    private let face = CGSize(width: 224, height: 120)

    @Test func theCardGoesBelowATopPillAndClearsIt() {
        let pillBottom: CGFloat = 962 - 12 - 28
        let frame = CardLayout.panelFrame(face: face, pillMidX: 800, pillTop: 0, visible: visible, edge: .below, pillBottom: pillBottom)
        let faceTop = frame.maxY - CardLayout.shadowMargin
        #expect(faceTop == pillBottom - CardLayout.pillGap)
        #expect(frame.maxY - CardLayout.shadowMargin <= pillBottom)
        #expect(visible.contains(frame))
        #expect(frame.midX == 800)
    }

    @Test func theCardScalesWithThePill() {
        let pillBottom: CGFloat = 962 - 24 - 56
        let frame = CardLayout.panelFrame(
            face: CGSize(width: 448, height: 240), pillMidX: 800, pillTop: 0, visible: visible, scale: 2, edge: .below,
            pillBottom: pillBottom
        )
        #expect(frame.maxY - 2 * CardLayout.shadowMargin == pillBottom - 2 * CardLayout.pillGap)
    }

    @Test func aCardTooTallForTheRoomBelowIsHeldOnTheScreen() {
        let frame = CardLayout.panelFrame(
            face: CGSize(width: 224, height: 2000), pillMidX: 800, pillTop: 0, visible: visible, edge: .below, pillBottom: 900
        )
        #expect(frame.minY == visible.minY)
    }

    @Test func aCardNearAScreenEdgeStaysOnTheScreenAcrossTheWidth() {
        let frame = CardLayout.panelFrame(face: face, pillMidX: 5, pillTop: 0, visible: visible, edge: .below, pillBottom: 900)
        #expect(frame.minX == visible.minX)
    }

    @Test func aboveIsUnchanged() {
        let frame = CardLayout.panelFrame(face: face, pillMidX: 800, pillTop: 120, visible: visible)
        let explicit = CardLayout.panelFrame(face: face, pillMidX: 800, pillTop: 120, visible: visible, edge: .above)
        #expect(frame == explicit)
        #expect(frame.minY == 120 + CardLayout.pillGap - CardLayout.shadowMargin)
    }
}

@MainActor
@Suite struct PillPositionControllerTests {
    private let screen = PillPlacement.Screen(
        frame: CGRect(x: 0, y: 0, width: 1500, height: 900), visibleFrame: CGRect(x: 0, y: 0, width: 1500, height: 870)
    )

    private func make(
        skin: PillSkinKind = .classic, position: PillPosition
    ) -> (controller: PillController, defaults: UserDefaults) {
        _ = NSApplication.shared
        let defaults = UserDefaults(suiteName: "pill-position-controller-\(UUID().uuidString)")!
        PillSkinPreference.set(skin, in: defaults)
        PillSizePreference.set(.standard, in: defaults)
        PillPositionPreference.set(position, in: defaults)
        let controller = PillController(level: { .silence }, defaults: defaults)
        controller.screensSource = { [screen] }
        controller.pointerSource = { CGPoint(x: 100, y: 100) }
        return (controller, defaults)
    }

    @Test func aTopPillShowsAtTheTopCentreUnderTheMenuBar() {
        for kind in PillSkinKind.allCases where kind != .notch {
            let (controller, _) = make(skin: kind, position: .top)
            controller.showRecording()
            let frame = controller.panel.frame
            let capsule = controller.skin.bodyFrame
            #expect(controller.position == .top && controller.skin.anchor == .top)
            #expect(frame.midX == 750)
            // Whichever skin, the capsule's top edge is the top inset under the visible frame.
            #expect(frame.minY + capsule.maxY == screen.visibleFrame.maxY - PillPlacement.topInset)
            controller.hide()
        }
    }

    @Test func aBottomPillIsWhereItAlwaysWas() {
        for kind in PillSkinKind.allCases where kind != .notch {
            let (controller, _) = make(skin: kind, position: .bottom)
            controller.showRecording()
            let capsule = controller.skin.bodyFrame
            #expect(controller.position == .bottom && controller.skin.anchor == .bottom)
            #expect(controller.panel.frame.minY + capsule.minY == screen.visibleFrame.minY + PillPlacement.bottomInset)
            controller.hide()
        }
    }

    @Test func aMessageGrowsDownwardFromATopPill() {
        let (controller, _) = make(position: .top)
        controller.showRecording()
        let resting = controller.skin.bodyFrame
        controller.showMessage(PillMessage("Mouthtype is busy", detail: "Try again in a moment"), duration: 60)
        let message = controller.skin.bodyFrame
        #expect(controller.skin.messageSize.height > ClassicPillLayout.height)
        #expect(message.maxY == resting.maxY)
        #expect(message.minY < resting.minY)
        controller.hide()
    }

    @Test func aMessageGrowsUpwardFromABottomPill() {
        let (controller, _) = make(position: .bottom)
        controller.showRecording()
        let resting = controller.skin.bodyFrame
        controller.showMessage(PillMessage("Mouthtype is busy", detail: "Try again in a moment"), duration: 60)
        let message = controller.skin.bodyFrame
        #expect(message.minY == resting.minY)
        #expect(message.maxY > resting.maxY)
        controller.hide()
    }

    @Test func aPositionChangeWaitsForTheNextShow() {
        let (controller, defaults) = make(position: .bottom)
        controller.showRecording()
        PillPositionPreference.set(.top, in: defaults)
        controller.setSkin(.classic)
        #expect(controller.position == .bottom && controller.skin.anchor == .bottom)
        controller.hide()
        controller.showRecording()
        #expect(controller.position == .top && controller.skin.anchor == .top)
        controller.hide()
    }

    @Test func aPositionChangeWhileHiddenAppliesToTheSkinAlreadyInstalled() {
        let (controller, defaults) = make(skin: .hifi, position: .bottom)
        let skin = controller.skin
        PillPositionPreference.set(.top, in: defaults)
        controller.setSkin(.hifi)
        #expect(controller.skin === skin)
        #expect(controller.position == .top && controller.skin.anchor == .top)
    }

    @Test func aSkinSwitchKeepsThePosition() {
        let (controller, _) = make(position: .top)
        controller.setSkin(.hifi)
        #expect(controller.skin is HiFiPillView && controller.skin.anchor == .top)
        controller.setSkin(.matrix)
        #expect(controller.skin is MatrixPillView && controller.skin.anchor == .top)
    }

    @Test func matrixAndMinimalOnlyFoldTheCardIntoABottomPill() {
        for kind in [PillSkinKind.matrix, .minimal] {
            let bottom = make(skin: kind, position: .bottom).controller
            #expect(bottom.skin.growsIntoCard)
            let top = make(skin: kind, position: .top).controller
            #expect(!top.skin.growsIntoCard)
            #expect(top.skin.grownFrame == nil && top.skin.cardFrame == nil)
        }
    }

    @Test func aTopPillHasNoMergerAndTheCardHangsFromItsBottomEdge() throws {
        let (controller, _) = make(skin: .matrix, position: .top)
        let anchor = try #require(controller.cardAnchor())
        #expect(anchor.position == .top && anchor.merger == nil && anchor.maxFaceHeight == nil)
        let height = PillSkinKind.matrix.pillHeight
        #expect(anchor.bottom == screen.visibleFrame.maxY - PillPlacement.topInset - height)
        #expect(anchor.midX == 750)
        let panel = CardLayout.panelFrame(
            face: CGSize(width: 224, height: 100), pillMidX: anchor.midX, pillTop: anchor.top, visible: anchor.visible,
            edge: .below, pillBottom: anchor.bottom
        )
        #expect(panel.maxY - CardLayout.shadowMargin <= anchor.bottom - CardLayout.pillGap)
        #expect(anchor.visible.contains(panel))
    }

    @Test func aBottomPillKeepsItsMergerAndAnchorsAsBefore() throws {
        let (controller, _) = make(skin: .matrix, position: .bottom)
        let anchor = try #require(controller.cardAnchor())
        #expect(anchor.position == .bottom && anchor.merger != nil && anchor.maxFaceHeight != nil)
        #expect(anchor.top == screen.visibleFrame.minY + PillPlacement.bottomInset + PillSkinKind.matrix.pillHeight)
    }

    @Test func aTopPillRefusesToGrowIntoACard() {
        let (controller, _) = make(skin: .minimal, position: .top)
        let view = DeliveryCardView(frame: .zero)
        let grew = controller.growCard(
            view: view, face: CGSize(width: 224, height: 100),
            readout: CardReadout(label: "Undo", isClock: true, tone: .alert, progress: 1)
        )
        #expect(!grew && !controller.isGrown)
    }

    @Test func theLivePreviewReadoutSitsOnTheFarSideOfTheTopPill() {
        for scale in [PillScale.standard, .large] {
            let panel = PillGeometry.panelSize(for: scale)
            let bottom = PillController.previewFrame(panelSize: panel, scale: scale)
            let top = PillController.previewFrame(panelSize: panel, scale: scale, position: .top)
            #expect(bottom.minY > PillGeometry.verticalMargin + ClassicPillLayout.height * scale.factor)
            #expect(top.maxY < panel.height - PillGeometry.verticalMargin - ClassicPillLayout.height * scale.factor)
            #expect(top.minY >= 0 && top.size == bottom.size && top.minX == bottom.minX)
            // The same gap from the pill, either side.
            #expect(
                bottom.minY - (PillGeometry.verticalMargin + ClassicPillLayout.height * scale.factor)
                    == (panel.height - PillGeometry.verticalMargin - ClassicPillLayout.height * scale.factor) - top.maxY)
        }
    }
}

@MainActor
@Suite struct PillPositionRenderTests {
    private let backing: CGFloat = 2

    /// Renders `view` over a transparent canvas the size of its panel and returns the alpha of each row, top row first.
    private func rowAlphas(_ view: any PillSkinView, scale: PillScale) throws -> [UInt8] {
        let canvas = PillGeometry.panelSize(for: scale)
        let width = Int(canvas.width * backing), height = Int(canvas.height * backing)
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
        context.scaleBy(x: backing, y: backing)
        view.renderOffscreen(in: context)
        let data = try #require(context.data)
        let rowBytes = context.bytesPerRow
        let bytes = data.bindMemory(to: UInt8.self, capacity: rowBytes * height)
        // The bitmap's row 0 is the top of the image.
        return (0..<height).map { row in
            (0..<width).map { bytes[row * rowBytes + $0 * 4 + 3] }.max() ?? 0
        }
    }

    private func inkBand(_ alphas: [UInt8]) -> ClosedRange<Int>? {
        guard let first = alphas.firstIndex(where: { $0 > 40 }), let last = alphas.lastIndex(where: { $0 > 40 }) else { return nil }
        return first...last
    }

    @Test func everySkinDrawsItsCapsuleNearTheEdgeItIsAnchoredTo() throws {
        _ = NSApplication.shared
        FontRegistry.registerBundledFonts()
        for scale in [PillScale.standard, .large] {
            let frame = NSRect(origin: .zero, size: PillGeometry.panelSize(for: scale))
            for kind in PillSkinKind.allCases where kind != .notch {
                for anchor in [PillAnchor.bottom, .top] {
                    let view = try PillSkinFactory.make(kind, frame: frame, scale: scale)
                    view.anchor = anchor
                    if let squircle = view as? SquirclePillView { squircle.reduceMotionOverride = true }
                    view.appear(reduceMotion: true)
                    view.showRecording(locked: false)
                    view.showFractions([0.1, 0.25, 0.45, 0.7, 0.95, 0.6, 0.85, 0.5, 0.3, 0.05])
                    let band = try #require(inkBand(try rowAlphas(view, scale: scale)))
                    let rows = Int(frame.height * backing)
                    let margin = Int(PillGeometry.verticalMargin * backing)
                    switch anchor {
                    case .top:
                        // Shadows reach a few points past the body but never to the far half of the panel.
                        #expect(band.lowerBound >= margin - Int(8 * backing) && band.upperBound < rows / 2, "\(kind) \(scale)")
                    case .bottom:
                        #expect(band.upperBound <= rows - margin + Int(8 * backing) && band.lowerBound >= rows / 2, "\(kind) \(scale)")
                    }
                }
            }
        }
    }

    @Test func aTopMessageHangsDownFromTheSameTopEdgeAsTheHeldPill() throws {
        _ = NSApplication.shared
        let frame = NSRect(origin: .zero, size: PillGeometry.panelSize)
        let held = try PillSkinFactory.make(.classic, frame: frame, scale: .standard)
        held.anchor = .top
        held.appear(reduceMotion: true)
        held.showRecording(locked: false)
        let message = try PillSkinFactory.make(.classic, frame: frame, scale: .standard)
        message.anchor = .top
        message.appear(reduceMotion: true)
        message.showMessage(PillMessage("Mouthtype is busy", detail: "Try again in a moment"), overRecording: false)
        let heldBand = try #require(inkBand(try rowAlphas(held, scale: .standard)))
        let messageBand = try #require(inkBand(try rowAlphas(message, scale: .standard)))
        #expect(abs(messageBand.lowerBound - heldBand.lowerBound) <= Int(2 * backing))
        #expect(messageBand.upperBound > heldBand.upperBound)
    }
}

@MainActor
@Suite struct PillPositionSettingsTests {
    @Test func theModelPersistsThePositionAndTellsThePill() {
        let name = "PillPositionSettings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        var selected: [PillSkinKind] = []
        let model = SettingsModel(defaults: defaults, onSkinChanged: { selected.append($0) })
        #expect(model.pillPosition == .bottom)
        model.setPillPosition(.top)
        #expect(model.pillPosition == .top && PillPositionPreference.current(defaults) == .top)
        #expect(selected == [.classic])
        let reloaded = SettingsModel(defaults: defaults)
        #expect(reloaded.pillPosition == .top)
    }
}
