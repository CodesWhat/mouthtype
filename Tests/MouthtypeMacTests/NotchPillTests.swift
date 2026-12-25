import AppKit
import MouthtypeTestSupport
import Testing

@testable import MouthtypeMac

/// A 14-inch notch Mac's built-in display, as the numbers the system reports: a 32 pt menu bar band that is also the
/// safe area, and two top strips 656 pt wide either side of a 200 pt housing.
private let notchScreen = PillPlacement.Screen(
    frame: CGRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 950),
    safeAreaTop: 32, auxLeftWidth: 656, auxRightWidth: 656
)
/// An external display to the right of it: no notch, a 25 pt menu bar, and an origin that isn't zero.
private let externalScreen = PillPlacement.Screen(
    frame: CGRect(x: 1512, y: -200, width: 2560, height: 1440), visibleFrame: CGRect(x: 1512, y: -200, width: 2560, height: 1415)
)

@Suite struct NotchGeometryTests {
    @Test func aNotchScreenMeasuresTheHousingFromItsTwoTopAreas() {
        let notch = NotchGeometry.measure(notchScreen)
        #expect(notch.hasNotch)
        // 1512 - 656 - 656 = 200, with a 2 pt tuck either side.
        #expect(notch.width == 200 + 2 * NotchGeometry.tuck)
        #expect(notch.height == 32)
    }

    @Test func aNotchlessScreenGetsAVirtualCoreAndTheMenuBarHeight() {
        let notch = NotchGeometry.measure(externalScreen)
        #expect(!notch.hasNotch)
        #expect(notch.width == NotchGeometry.virtualWidth)
        #expect(notch.height == 25)
    }

    @Test func anExternalScreenWithAnOriginMeasuresTheSameAsOneAtZero() {
        var shifted = externalScreen
        shifted.frame.origin = .zero
        shifted.visibleFrame.origin = .zero
        #expect(NotchGeometry.measure(shifted) == NotchGeometry.measure(externalScreen))
    }

    @Test func missingTopAreasFallBackToTheFixedWidth() {
        for (left, right) in [(nil, nil), (656, nil), (nil, 656)] as [(CGFloat?, CGFloat?)] {
            var screen = notchScreen
            screen.auxLeftWidth = left
            screen.auxRightWidth = right
            let notch = NotchGeometry.measure(screen)
            #expect(notch.hasNotch && notch.height == 32)
            #expect(notch.width == NotchGeometry.fallbackWidth + 2 * NotchGeometry.tuck)
        }
    }

    @Test func topAreasThatLeaveNothingBetweenThemFallBackToo() {
        var screen = notchScreen
        screen.auxLeftWidth = 800
        screen.auxRightWidth = 800
        #expect(NotchGeometry.measure(screen).width == NotchGeometry.fallbackWidth + 2 * NotchGeometry.tuck)
    }

    @Test func aZeroSafeAreaMeansNoNotchWhateverTheTopAreasSay() {
        var screen = notchScreen
        screen.safeAreaTop = 0
        let notch = NotchGeometry.measure(screen)
        #expect(!notch.hasNotch)
        #expect(notch.width == NotchGeometry.virtualWidth)
        #expect(notch.height == 32)
    }

    @Test func aHiddenMenuBarUsesTheStatusBarThicknessThenTheFallback() {
        var screen = externalScreen
        screen.visibleFrame = screen.frame
        #expect(NotchGeometry.menuBarHeight(screen, statusBarThickness: 22) == 22)
        #expect(NotchGeometry.menuBarHeight(screen, statusBarThickness: 0) == NotchGeometry.fallbackHeight)
        #expect(NotchGeometry.measure(screen, statusBarThickness: 22).height == 22)
    }
}

@Suite struct NotchPillLayoutTests {
    typealias L = NotchPillLayout
    private let notch = NotchGeometry.Notch(hasNotch: true, width: 204, height: 32)
    private let bounds = NotchPillLayout.panelSize

    private var modes: [L.Mode] { [.hold, .locked, .processing, .message(width: 320, height: 56)] }

    @Test(arguments: [CGFloat(1), 2]) func theBodyIsCentredOnTheNotchAndFlushWithTheTop(scale: CGFloat) {
        for mode in modes {
            let body = L.bodyRect(mode, notch: notch, bounds: bounds, scale: scale)
            #expect(abs(body.midX - bounds.width / 2) <= 1 / scale)
            #expect(body.maxY == bounds.height)
        }
    }

    @Test func theBodyIsTheNotchPlusAWingEitherSideAndHangsSixPointsLower() {
        let hold = L.bodyRect(.hold, notch: notch, bounds: bounds, scale: 2)
        #expect(hold.width == 204 + 2 * L.holdWing && hold.height == 32 + L.drop)
        let locked = L.bodyRect(.locked, notch: notch, bounds: bounds, scale: 2)
        #expect(locked.width == 204 + 2 * L.lockedWing && locked.height == hold.height)
        #expect(L.bodyRect(.processing, notch: notch, bounds: bounds, scale: 2) == hold)
    }

    @Test(arguments: [CGFloat(1), 2]) func theWingsAreSymmetricAndMeetTheNotch(scale: CGFloat) {
        for mode in modes {
            let body = L.bodyRect(mode, notch: notch, bounds: bounds, scale: scale)
            let wings = L.wingRects(body: body, notch: notch, scale: scale)
            let hole = L.collapsedRect(notch: notch, bounds: bounds, scale: scale)
            #expect(abs(wings.left.width - wings.right.width) <= 2 / scale)
            #expect(wings.left.maxX == hole.minX && wings.right.minX == hole.maxX)
            #expect(wings.left.minX == body.minX && wings.right.maxX == body.maxX)
            // The wings are the menu bar band, not the lip under it.
            #expect(wings.left.height == notch.height && wings.left.maxY == body.maxY)
        }
    }

    @Test func theCollapsedRectIsTheNotchItself() {
        let hole = L.collapsedRect(notch: notch, bounds: bounds, scale: 2)
        #expect(hole.width == notch.width && hole.height == notch.height)
        #expect(hole.midX == bounds.width / 2 && hole.maxY == bounds.height)
        for mode in modes {
            #expect(L.bodyRect(mode, notch: notch, bounds: bounds, scale: 2).contains(hole))
        }
    }

    @Test(arguments: [CGFloat(1), 2]) func widthsSnapToAnEvenNumberOfDevicePixels(scale: CGFloat) {
        let odd = GeometryHelper.notch(width: 203.3)
        for mode in modes {
            let size = L.bodySize(mode, notch: odd, scale: scale)
            #expect((size.width * scale).truncatingRemainder(dividingBy: 2) == 0)
            #expect((size.height * scale).truncatingRemainder(dividingBy: 1) == 0)
            let body = L.bodyRect(mode, notch: odd, bounds: bounds, scale: scale)
            #expect((body.minX * scale).truncatingRemainder(dividingBy: 1) == 0)
        }
    }

    @Test func theControlsSitInsideTheirWingsAndNeverOverlapTheNotch() {
        let body = L.bodyRect(.locked, notch: notch, bounds: bounds, scale: 2)
        let wings = L.wingRects(body: body, notch: notch, scale: 2)
        let hole = L.collapsedRect(notch: notch, bounds: bounds, scale: 2)
        let frames = L.controlFrames(wings: wings)
        let cancel = frames[.cancel]!, stop = frames[.stop]!
        #expect(wings.left.contains(cancel) && wings.right.contains(stop))
        #expect(!cancel.intersects(hole) && !stop.intersects(hole))
        #expect(cancel.midX < hole.minX && stop.midX > hole.maxX)
        #expect(abs((cancel.minX - body.minX) - (body.maxX - stop.maxX)) <= 1)
        // Their padded click targets don't reach the notch either.
        #expect(!PillHit.target(for: cancel).intersects(hole) && !PillHit.target(for: stop).intersects(hole))
    }

    @Test func theLampTimerAndMeterFitTheirWingsInHoldAndLocked() {
        for mode in [L.Mode.hold, .locked] {
            let body = L.bodyRect(mode, notch: notch, bounds: bounds, scale: 2)
            let wings = L.wingRects(body: body, notch: notch, scale: 2)
            let locked = mode == .locked
            let cluster = L.clusterFrame(leftWing: wings.left, locked: locked)
            #expect(wings.left.contains(cluster))
            #expect(L.lampFrame(cluster: CGRect(origin: .zero, size: cluster.size)).maxX < L.timerFrame(cluster: cluster).minX + cluster.minX)
            let region = L.barsRegion(rightWing: wings.right, locked: locked)
            #expect(wings.right.contains(region) && region.width >= L.barsSpan)
            if locked {
                let stop = L.controlFrames(wings: wings)[.stop]!
                let cancel = L.controlFrames(wings: wings)[.cancel]!
                #expect(region.maxX <= stop.minX && cluster.minX >= cancel.maxX)
            }
        }
    }

    @Test func theBarsSitCentredInTheirRegionAndStayInTheBand() {
        let region = CGRect(x: 400, y: 168, width: 60, height: 32)
        let heights = (0..<BarModel.barCount).map { L.barHeight(fraction: Float($0) / 9, scale: 2) }
        let frames = L.barFrames(region: region, heights: heights, scale: 2)
        #expect(frames.count == BarModel.barCount)
        #expect(abs((frames.first!.minX + frames.last!.maxX) / 2 - region.midX) <= 1)
        for frame in frames {
            #expect(abs(frame.midY - region.midY) < 0.01)
            #expect(frame.height >= L.barWidth && frame.height <= L.maxBarHeight && region.contains(frame))
        }
        #expect(heights.first! == L.barWidth && heights.last! == L.maxBarHeight)
        #expect(heights == heights.sorted())
        #expect(L.barHeight(fraction: .nan, scale: 2) == L.barWidth)
    }

    @Test func aMessageGrowsDownwardOnly() {
        let hold = L.bodyRect(.hold, notch: notch, bounds: bounds, scale: 2)
        let message = L.bodyRect(.message(width: 300, height: 56), notch: notch, bounds: bounds, scale: 2)
        #expect(message.maxY == hold.maxY)
        #expect(message.height == hold.height + 56)
        #expect(message.minY < hold.minY)
        #expect(message.width == hold.width)
        // A message wider than the held tab widens it, still centred.
        let wide = L.bodyRect(.message(width: 320, height: 56), notch: GeometryHelper.notch(width: 40), bounds: bounds, scale: 2)
        #expect(wide.width == 320 && abs(wide.midX - bounds.width / 2) <= 0.5)
    }

    @Test func theWidestTabAndTallestMessageFitThePanel() {
        for width in [GeometryHelper.virtualWidth, 184, 204, 260, 300] {
            let big = GeometryHelper.notch(width: width, height: 44)
            for mode in modes + [.message(width: ClassicPillLayout.messageCap, height: L.messageRoom(big))] {
                let body = L.bodyRect(mode, notch: big, bounds: bounds, scale: 2)
                #expect(body.minX >= 0 && body.maxX <= bounds.width && body.minY >= 0 && body.maxY == bounds.height, "\(width) \(mode)")
            }
        }
    }

    @Test func theOutlineFillsItsRectAndFlaresAtTheTopCorners() {
        let rect = CGRect(x: 90, y: 162, width: 380, height: 38)
        let path = L.bodyPath(rect: rect)
        #expect(path.boundingBoxOfPath == rect)
        #expect(path.contains(CGPoint(x: rect.midX, y: rect.midY)))
        // Rounded at the bottom, straight in the sides, flared at the top.
        #expect(!path.contains(CGPoint(x: rect.minX + 1, y: rect.minY + 1)))
        #expect(!path.contains(CGPoint(x: rect.maxX - 1, y: rect.minY + 1)))
        #expect(!path.contains(CGPoint(x: rect.minX + 4, y: rect.midY)))
        #expect(path.contains(CGPoint(x: rect.minX + L.topRadius + 1, y: rect.midY)))
        #expect(path.contains(CGPoint(x: rect.minX + 16, y: rect.maxY - 1)))
        #expect(path.contains(CGPoint(x: rect.minX + 6, y: rect.maxY - 0.5)))
        #expect(!path.contains(CGPoint(x: rect.minX + 1, y: rect.maxY - 4)))
    }

    @Test func everyOutlineHasTheSameShapeSoOneAnimatesIntoAnother() {
        func elementCount(_ path: CGPath) -> Int {
            var count = 0
            path.applyWithBlock { _ in count += 1 }
            return count
        }
        let full = L.bodyPath(rect: CGRect(x: 90, y: 162, width: 380, height: 38))
        let collapsed = L.bodyPath(rect: L.collapsedRect(notch: notch, bounds: bounds, scale: 2))
        let tiny = L.bodyPath(rect: CGRect(x: 0, y: 0, width: 3, height: 2))
        #expect(elementCount(full) == elementCount(collapsed) && elementCount(full) == elementCount(tiny))
        #expect(tiny.boundingBoxOfPath == CGRect(x: 0, y: 0, width: 3, height: 2))
    }
}

/// Builds notches that a measured screen wouldn't give, for the layout tests.
private enum GeometryHelper {
    static let virtualWidth = NotchGeometry.virtualWidth
    static func notch(width: CGFloat, height: CGFloat = 32) -> NotchGeometry.Notch {
        NotchGeometry.Notch(hasNotch: true, width: width, height: height)
    }
}

@Suite struct NotchPillPlacementTests {
    private let panel = NotchPillLayout.panelSize

    @Test func aNotchScreenIsFlushWithTheTopOfTheFrameAndCentredOnTheNotch() throws {
        let placed = try #require(
            PillPlacement.notchOrigin(pointer: CGPoint(x: 400, y: 400), screens: [notchScreen], panelSize: panel))
        #expect(placed.notch.hasNotch)
        #expect(placed.origin.y + panel.height == notchScreen.frame.maxY)
        #expect(placed.origin.x + panel.width / 2 == notchScreen.frame.midX)
    }

    @Test func aNotchlessScreenHangsFromTheBottomOfTheMenuBar() throws {
        let placed = try #require(
            PillPlacement.notchOrigin(pointer: CGPoint(x: 2000, y: 400), screens: [notchScreen, externalScreen], panelSize: panel))
        #expect(!placed.notch.hasNotch && placed.notch.height == 25)
        #expect(placed.origin.y + panel.height == externalScreen.visibleFrame.maxY)
        #expect(placed.origin.x + panel.width / 2 == externalScreen.visibleFrame.midX)
    }

    @Test func aDockOnTheSideDoesNotShiftTheTabOffTheDisplaysCentre() throws {
        var screen = externalScreen
        screen.visibleFrame = CGRect(x: screen.frame.minX + 80, y: screen.frame.minY, width: screen.frame.width - 80, height: 1415)
        let placed = try #require(PillPlacement.notchOrigin(pointer: CGPoint(x: 2000, y: 400), screens: [screen], panelSize: panel))
        #expect(placed.origin.x + panel.width / 2 == screen.frame.midX)
        #expect(placed.origin.y + panel.height == screen.visibleFrame.maxY)
    }

    @Test func aPreferredDisplayWinsOverThePointerWhileItExists() throws {
        var built = notchScreen
        built.id = 1
        var external = externalScreen
        external.id = 2
        let pointer = CGPoint(x: 2000, y: 400)
        let kept = try #require(PillPlacement.notchOrigin(pointer: pointer, screens: [built, external], panelSize: panel, preferring: 1))
        #expect(kept.notch.hasNotch)
        let gone = try #require(PillPlacement.notchOrigin(pointer: pointer, screens: [external], panelSize: panel, preferring: 1))
        #expect(!gone.notch.hasNotch)
    }

    @Test func aHiddenMenuBarPutsItAtTheScreenEdge() throws {
        var screen = externalScreen
        screen.visibleFrame = screen.frame
        let placed = try #require(PillPlacement.notchOrigin(pointer: CGPoint(x: 2000, y: 400), screens: [screen], panelSize: panel))
        #expect(placed.origin.y + panel.height == screen.frame.maxY)
    }

    @Test func aPointerOffEveryScreenUsesTheFirst() throws {
        let placed = try #require(
            PillPlacement.notchOrigin(pointer: CGPoint(x: -5000, y: 5000), screens: [notchScreen, externalScreen], panelSize: panel))
        #expect(placed.notch.hasNotch)
    }

    @Test func noScreensGivesNothing() {
        #expect(PillPlacement.notchOrigin(pointer: .zero, screens: [], panelSize: panel) == nil)
    }
}

@MainActor
@Suite struct NotchPillControllerTests {
    private func make(
        position: PillPosition = .bottom, size: PillSize = .small, screens: [PillPlacement.Screen] = [notchScreen]
    ) -> PillController {
        _ = NSApplication.shared
        let defaults = TestDefaults.make("notch-pill")
        PillSkinPreference.set(.notch, in: defaults)
        PillSizePreference.set(size, in: defaults)
        PillPositionPreference.set(position, in: defaults)
        let controller = PillController(level: { .silence }, defaults: defaults)
        controller.screensSource = { screens }
        controller.pointerSource = { CGPoint(x: 100, y: 100) }
        controller.statusBarThickness = { 24 }
        return controller
    }

    private func notch(of controller: PillController) -> NotchGeometry.Notch? { (controller.skin as? NotchPillView)?.notch }

    @Test func theTabIsFlushWithTheTopOfANotchScreenAndGrowsOutOfItsNotch() {
        let controller = make()
        controller.showRecording()
        let frame = controller.panel.frame
        #expect(controller.skinKind == .notch && controller.skin is NotchPillView)
        #expect(frame.maxY == notchScreen.frame.maxY && frame.midX == notchScreen.frame.midX)
        #expect(frame.size == NotchPillLayout.panelSize)
        #expect(notch(of: controller) == NotchGeometry.measure(notchScreen))
        #expect(controller.skin.bodyFrame.maxY == frame.height)
        #expect(controller.panel.allowsTopFlush)
        controller.hide()
    }

    @Test func aNotchlessScreenHangsTheTabFromTheMenuBar() {
        let controller = make(screens: [externalScreen])
        controller.showRecording()
        #expect(controller.panel.frame.maxY == externalScreen.visibleFrame.maxY)
        #expect(notch(of: controller) == NotchGeometry.measure(externalScreen, statusBarThickness: 24))
        controller.hide()
    }

    @Test func itFollowsThePointerToAnotherDisplayAndItsNotch() {
        let controller = make(screens: [notchScreen, externalScreen])
        controller.pointerSource = { CGPoint(x: 3000, y: 100) }
        controller.showRecording()
        #expect(controller.panel.frame.midX == externalScreen.visibleFrame.midX)
        #expect(notch(of: controller)?.hasNotch == false)
        controller.hide()
    }

    @Test func positionAndSizeSettingsDoNotApply() {
        let controller = make(position: .bottom, size: .large)
        controller.showRecording()
        #expect(controller.position == .bottom && controller.effectivePosition == .top)
        #expect(controller.skin.anchor == .top)
        #expect(controller.pillScale == .small)
        #expect(controller.panel.frame.size == NotchPillLayout.panelSize)
        controller.hide()
    }

    @Test func otherSkinsKeepTheirOrdinaryPanelAndConstraint() {
        let controller = make()
        controller.showRecording()
        controller.hide()
        controller.setSkin(.classic)
        controller.showRecording()
        #expect(!controller.panel.allowsTopFlush)
        #expect(controller.panel.frame.size == PillGeometry.panelSize(for: .small))
        #expect(controller.panel.frame.minY == notchScreen.visibleFrame.minY + PillPlacement.bottomInset - PillController.pillPadding)
        controller.hide()
    }

    @Test func theTopFlushPanelIsLeftWhereItIsPlaced() {
        let controller = make()
        controller.showRecording()
        let flush = NSRect(x: 100, y: 800, width: 560, height: 200)
        #expect(controller.panel.constrainFrameRect(flush, to: NSScreen.main) == flush)
        controller.hide()
    }

    @Test func aMessageGrowsDownwardAndTheCardGoesBelowItWithoutFoldingIn() throws {
        let controller = make()
        controller.showRecording()
        let resting = controller.skin.bodyFrame
        controller.showMessage(PillMessage("Mouthtype is busy", detail: "Try again in a moment"), duration: 60)
        let message = controller.skin.bodyFrame
        #expect(message.maxY == resting.maxY && message.minY < resting.minY)
        #expect(controller.skin.messageSize == message.size)
        #expect(!controller.skin.growsIntoCard)
        let anchor = try #require(controller.cardAnchor())
        #expect(anchor.position == .top && anchor.merger == nil && anchor.maxFaceHeight != nil && anchor.style == .classic)
        // The card hangs from the tab's lower edge, which is where the message ends.
        #expect(anchor.bottom == controller.panel.frame.minY + message.minY)
        controller.hide()
    }

    @Test func theCardClearsTheRestingTabWhileItIsDown() throws {
        let controller = make()
        let anchor = try #require(controller.cardAnchor())
        let height = NotchPillLayout.restingHeight(NotchGeometry.measure(notchScreen))
        #expect(anchor.bottom == notchScreen.frame.maxY - height)
        let panel = CardLayout.panelFrame(
            face: CGSize(width: 300, height: 120), pillMidX: anchor.midX, pillTop: anchor.top, visible: anchor.visible,
            scale: 1, edge: .below, pillBottom: anchor.bottom)
        #expect(panel.maxY - CardLayout.shadowMargin <= anchor.bottom - CardLayout.pillGap + 0.5)
    }

    @Test func theTabAndItsCardStayOnTheirDisplayWhenThePointerMoves() throws {
        var built = notchScreen
        built.id = 1
        var external = externalScreen
        external.id = 2
        let controller = make(screens: [built, external])
        controller.showRecording()
        controller.pointerSource = { CGPoint(x: 2000, y: 400) }
        let anchor = try #require(controller.cardAnchor())
        #expect(anchor.visible == built.visibleFrame)
        #expect(anchor.midX == built.frame.midX)
        // A rearranged display set refreshes that display's geometry instead of following the pointer.
        var moved = built
        moved.frame.origin.x += 300
        moved.visibleFrame.origin.x += 300
        controller.screensSource = { [moved, external] }
        controller.screensChanged()
        #expect(controller.panel.frame.midX == moved.frame.midX)
        // Once it is gone the tab falls back to the pointer's display.
        controller.screensSource = { [external] }
        controller.screensChanged()
        #expect(controller.panel.frame.maxY == external.visibleFrame.maxY)
        controller.hide()
    }

    @Test func lockedControlsSitInTheWingsAndNotOverTheNotch() {
        let controller = make()
        controller.showHandsFree()
        let frames = controller.skin.controlFrames
        let hole = NotchPillLayout.collapsedRect(
            notch: NotchGeometry.measure(notchScreen), bounds: controller.host.bounds.size, scale: 2)
        #expect(Set(frames.keys) == [.cancel, .stop])
        for frame in frames.values {
            #expect(controller.host.bounds.contains(frame) && !PillHit.target(for: frame).intersects(hole))
        }
        controller.hide()
    }

    @Test func aScreenChangeMovesAPillThatIsUpAndLeavesOneThatIsDown() {
        let controller = make(screens: [notchScreen])
        var screens = [notchScreen]
        controller.screensSource = { screens }
        controller.screensChanged()
        let before = controller.panel.frame
        screens = [externalScreen]
        controller.screensChanged()
        #expect(controller.panel.frame == before)
        controller.showRecording()
        #expect(controller.panel.frame.maxY == externalScreen.visibleFrame.maxY)
        screens = [notchScreen]
        controller.screensChanged()
        #expect(controller.panel.frame.maxY == notchScreen.frame.maxY)
        #expect(notch(of: controller)?.hasNotch == true)
        controller.hide()
    }
}

@MainActor
@Suite struct NotchPillRenderTests {
    private let backing: CGFloat = 2
    private let size = NotchPillLayout.panelSize

    private struct Image {
        let width: Int, height: Int, bytes: [UInt8], backing: CGFloat

        /// The colour at a point in view coordinates (origin bottom left), unpremultiplied to 0...1.
        func pixel(_ point: CGPoint) -> (r: Double, g: Double, b: Double, a: Double) {
            let col = min(width - 1, max(0, Int(point.x * backing)))
            let row = min(height - 1, max(0, height - 1 - Int(point.y * backing)))
            let i = (row * width + col) * 4
            let a = Double(bytes[i + 3]) / 255
            guard a > 0 else { return (0, 0, 0, 0) }
            return (Double(bytes[i]) / 255 / a, Double(bytes[i + 1]) / 255 / a, Double(bytes[i + 2]) / 255 / a, a)
        }

        func luminance(_ point: CGPoint) -> Double {
            let p = pixel(point)
            return 0.2126 * p.r + 0.7152 * p.g + 0.0722 * p.b
        }

        /// The leftmost and rightmost columns that hold anything, in points.
        var opaqueSpan: ClosedRange<CGFloat>? {
            var low = width, high = -1
            for row in 0..<height {
                for col in 0..<width where bytes[(row * width + col) * 4 + 3] > 8 {
                    low = min(low, col)
                    high = max(high, col)
                }
            }
            return high >= low ? (CGFloat(low) / backing)...(CGFloat(high + 1) / backing) : nil
        }

        /// The rows that hold anything, as points down from the top.
        var opaqueDepth: CGFloat {
            let last = (0..<height).last { row in (0..<width).contains { bytes[(row * width + $0) * 4 + 3] > 128 } } ?? -1
            return CGFloat(last + 1) / backing
        }
    }

    private func render(_ view: any PillSkinView) throws -> Image {
        let width = Int(size.width * backing), height = Int(size.height * backing)
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: backing, y: backing)
        view.renderOffscreen(in: context)
        let data = try #require(context.data)
        let bytes = Array(UnsafeBufferPointer(start: data.bindMemory(to: UInt8.self, capacity: width * height * 4), count: width * height * 4))
        return Image(width: width, height: height, bytes: bytes, backing: backing)
    }

    private func make(notch: NotchGeometry.Notch, appearance: NSAppearance.Name = .darkAqua) -> NotchPillView {
        _ = NSApplication.shared
        FontRegistry.registerBundledFonts()
        let view = NotchPillView(frame: NSRect(origin: .zero, size: size))
        view.appearance = NSAppearance(named: appearance)
        view.reduceMotionOverride = true
        view.notch = notch
        view.appear(reduceMotion: true)
        return view
    }

    nonisolated private static let notches: [NotchGeometry.Notch] = [
        NotchGeometry.measure(notchScreen), NotchGeometry.measure(externalScreen, statusBarThickness: 24),
    ]

    @Test(arguments: notches, [NSAppearance.Name.aqua, .darkAqua])
    func theBodyIsBlackInBothAppearancesAndTheWingContentIsLegible(notch: NotchGeometry.Notch, appearance: NSAppearance.Name) throws {
        let view = make(notch: notch, appearance: appearance)
        view.showRecording(locked: false)
        view.showFractions([0.3, 0.6, 0.9, 1, 0.8, 0.5, 0.9, 0.7, 0.4, 0.2])
        view.setElapsed(65)
        let image = try render(view)
        let body = view.bodyFrame
        let wings = NotchPillLayout.wingRects(body: body, notch: notch, scale: backing)
        // Between the wings the body is plain black, however light the appearance.
        let core = image.pixel(CGPoint(x: body.midX, y: body.maxY - notch.height / 2))
        #expect(core.a == 1 && core.r == 0 && core.g == 0 && core.b == 0)
        let lip = image.pixel(CGPoint(x: body.midX, y: body.minY + 1.5))
        #expect(lip.a == 1 && lip.r == 0)
        // The meter's tallest bar is near-white on it, and the lamp is red.
        let bright =
            stride(from: wings.right.minX, to: wings.right.maxX, by: 0.5).map {
                image.luminance(CGPoint(x: $0, y: wings.right.midY))
            }.max() ?? 0
        #expect(bright > 0.8, "\(notch) \(appearance)")
        let cluster = NotchPillLayout.clusterFrame(leftWing: wings.left, locked: false)
        let lamp = image.pixel(CGPoint(x: cluster.minX + NotchPillLayout.lampDiameter / 2, y: cluster.midY))
        #expect(lamp.a == 1 && lamp.r > 0.9 && lamp.g < 0.4)
        let timer =
            stride(from: cluster.minX + 12, to: cluster.maxX, by: 0.5).flatMap { x in
                stride(from: cluster.minY, to: cluster.maxY, by: 0.5).map { image.luminance(CGPoint(x: x, y: $0)) }
            }.max() ?? 0
        #expect(timer > 0.7, "\(notch) \(appearance)")
    }

    @Test(arguments: notches) func theDrawnWidthIsTheLayoutsBodyWidthInEveryState(notch: NotchGeometry.Notch) throws {
        for state in 0..<4 {
            let view = make(notch: notch)
            switch state {
            case 0: view.showRecording(locked: false)
            case 1: view.showRecording(locked: true)
            case 2: view.beginProcessing()
            default: view.showMessage(PillMessage("Nothing to paste"), overRecording: false)
            }
            let span = try #require(try render(view).opaqueSpan)
            let body = view.bodyFrame
            #expect(abs(span.lowerBound - body.minX) <= 2 && abs(span.upperBound - body.maxX) <= 2, "\(state) \(span) \(body)")
            #expect(body.maxY == size.height)
        }
    }

    @Test func lockedShowsBothDiscsOnTheirWings() throws {
        let notch = NotchGeometry.measure(notchScreen)
        let view = make(notch: notch)
        view.showRecording(locked: true)
        let image = try render(view)
        let frames = view.controlFrames
        let cancel = try #require(frames[.cancel]), stop = try #require(frames[.stop])
        // Inside each disc but off its glyph.
        let cancelDisc = image.luminance(CGPoint(x: cancel.minX + 2.5, y: cancel.midY))
        let stopDisc = image.luminance(CGPoint(x: stop.minX + 2.5, y: stop.midY))
        #expect(cancelDisc > 0.3 && stopDisc > 0.8)
        // A held recording has none.
        let held = make(notch: notch)
        held.showRecording(locked: false)
        #expect(held.controlFrames.isEmpty)
    }

    @Test func processingLightsARunOfBarsNotAllOfThem() throws {
        let notch = NotchGeometry.measure(notchScreen)
        let view = make(notch: notch)
        view.beginProcessing()
        view.updateProcessing(time: 0.5)
        let image = try render(view)
        let wings = NotchPillLayout.wingRects(body: view.bodyFrame, notch: notch, scale: backing)
        let column = stride(from: wings.right.minX, to: wings.right.maxX, by: 0.5)
        let tall = column.filter { x in image.luminance(CGPoint(x: x, y: wings.right.midY + 2.5)) > 0.5 }
        #expect(!tall.isEmpty)
        #expect((tall.last ?? 0) - (tall.first ?? 0) < NotchPillLayout.barsSpan)
        // Nothing on the left wing while it works.
        let cluster = NotchPillLayout.clusterFrame(leftWing: wings.left, locked: false)
        #expect(image.luminance(CGPoint(x: cluster.minX + 1, y: cluster.midY)) < 0.05)
    }

    /// The sign is the first run of red columns on the headline; a clear gap follows it before the text's ink.
    @Test func anErrorsWarningSignStandsClearOfItsHeadline() throws {
        let notch = NotchGeometry.measure(notchScreen)
        FontRegistry.registerBundledFonts()
        let view = make(notch: notch)
        view.showMessage(PillMessage("Paste failed", isError: true), overRecording: false)
        let image = try render(view)
        let body = view.bodyFrame
        let below = body.height - NotchPillLayout.restingHeight(notch)
        let inked = stride(from: body.minX + 4, to: body.maxX - 4, by: 0.5).map { x in
            stride(from: body.minY + 2, to: body.minY + below, by: 0.5).contains { y in
                let p = image.pixel(CGPoint(x: x, y: y))
                return p.r > 0.5 && p.g < 0.55
            }
        }
        let sign = try #require(inked.firstIndex(of: true))
        let signEnd = try #require(inked[sign...].firstIndex(of: false))
        let text = try #require(inked[signEnd...].firstIndex(of: true))
        #expect(CGFloat(signEnd - sign) * 0.5 >= NotchPillLayout.markSize, "the first run is the sign")
        #expect(CGFloat(text - signEnd) * 0.5 >= 4.5, "gap \(CGFloat(text - signEnd) * 0.5)")
    }

    @Test func aMessageDropsBelowTheNotchRowAndAnErrorKeepsItsTint() throws {
        let notch = NotchGeometry.measure(notchScreen)
        func redPixels(_ image: Image, in region: CGRect) -> Int {
            var count = 0
            for x in stride(from: region.minX, to: region.maxX, by: 0.5) {
                for y in stride(from: region.minY, to: region.maxY, by: 0.5) {
                    let p = image.pixel(CGPoint(x: x, y: y))
                    if p.a > 0.9 && p.r > 0.8 && p.g < 0.55 && p.b < 0.5 { count += 1 }
                }
            }
            return count
        }
        let plain = make(notch: notch)
        plain.showMessage(PillMessage("Pasted 12 words", detail: "Into Notes"), overRecording: false)
        let failed = make(notch: notch)
        failed.showMessage(PillMessage("Couldn\u{2019}t paste", detail: "Notes isn\u{2019}t accepting text", isError: true), overRecording: false)
        let plainImage = try render(plain), failedImage = try render(failed)
        let rest = NotchPillLayout.restingHeight(notch)
        #expect(plain.bodyFrame.height > rest && plain.bodyFrame.maxY == size.height)
        let below = CGRect(x: plain.bodyFrame.minX, y: plain.bodyFrame.minY, width: plain.bodyFrame.width, height: plain.bodyFrame.height - rest)
        #expect(plainImage.opaqueDepth == size.height - plain.bodyFrame.minY)
        #expect(redPixels(plainImage, in: below) == 0)
        #expect(redPixels(failedImage, in: CGRect(x: failed.bodyFrame.minX, y: failed.bodyFrame.minY, width: failed.bodyFrame.width, height: failed.bodyFrame.height - rest)) > 0)
        // The text is on the body, below the row, and the row itself is empty of it.
        let row = CGRect(x: plain.bodyFrame.minX + 12, y: plain.bodyFrame.maxY - notch.height, width: plain.bodyFrame.width - 24, height: notch.height)
        let ink =
            stride(from: row.minX, to: row.maxX, by: 1).flatMap { x in
                stride(from: row.minY, to: row.maxY, by: 1).map { plainImage.luminance(CGPoint(x: x, y: $0)) }
            }.max() ?? 0
        #expect(ink < 0.1)
        let textInk =
            stride(from: below.minX, to: below.maxX, by: 1).flatMap { x in
                stride(from: below.minY, to: below.maxY, by: 1).map { plainImage.luminance(CGPoint(x: x, y: $0)) }
            }.max() ?? 0
        #expect(textInk > 0.6)
    }

    @Test func theTabGrowsOutOfTheNotchOnTheLongerCurveAndGoesBackInOnTheShorterOne() throws {
        _ = NSApplication.shared
        let view = NotchPillView(frame: NSRect(origin: .zero, size: size))
        view.reduceMotionOverride = false
        view.appear(reduceMotion: false)
        view.showRecording(locked: false)
        let grow = animations(in: view, key: "path")
        #expect(grow.count == 1 && grow.first?.duration == NotchPillView.growDuration)
        // The wings come in after it has started.
        let fades = animations(in: view, key: "opacity").compactMap { $0 as? CABasicAnimation }
        #expect(fades.contains { $0.beginTime > 0 })
        view.disappear(reduceMotion: false) {}
        #expect(animations(in: view, key: "path").first?.duration == NotchPillView.leaveDuration)
    }

    @Test func theFirstExpansionIsASpringFromTheCollapsedNotch() throws {
        _ = NSApplication.shared
        let view = NotchPillView(frame: NSRect(origin: .zero, size: size))
        view.reduceMotionOverride = false
        view.appear(reduceMotion: false)
        view.showRecording(locked: false)
        let grow = try #require(animations(in: view, key: "path").first)
        #expect(grow is CASpringAnimation)
        #expect(grow.duration == NotchPillView.growDuration)
        let collapsed = NotchPillLayout.collapsedRect(notch: view.notch, bounds: size, scale: 2)
        let from = try #require(grow.fromValue)
        #expect(CFGetTypeID(from as CFTypeRef) == CGPath.typeID)
        #expect((from as! CGPath) == NotchPillLayout.bodyPath(rect: collapsed))
    }

    @Test func reduceMotionOnlyFadesAndNeverResizes() throws {
        _ = NSApplication.shared
        let view = NotchPillView(frame: NSRect(origin: .zero, size: size))
        view.reduceMotionOverride = true
        view.appear(reduceMotion: true)
        view.showRecording(locked: false)
        view.showRecording(locked: true)
        #expect(animations(in: view, key: "path").isEmpty)
        #expect(animations(in: view, key: "opacity").isEmpty == false)
        view.disappear(reduceMotion: true) {}
        #expect(animations(in: view, key: "path").isEmpty)
    }

    private func animations(in view: NSView, key: String) -> [CABasicAnimation] {
        func walk(_ layer: CALayer) -> [CABasicAnimation] {
            let own = (layer.animation(forKey: key) as? CABasicAnimation).map { [$0] } ?? []
            return own + (layer.sublayers ?? []).flatMap(walk)
        }
        return view.layer.map(walk) ?? []
    }
}

@MainActor
@Suite struct NotchPillStyleTests {
    @Test func theStyleIsNamedNotchAndIsOnThePicker() {
        #expect(PillSkinKind.notch.title == "Notch" && PillSkinKind.notch.rawValue == "notch")
        #expect(PillSkinKind.pickerKinds == [.classic, .matrix, .minimal, .hifi, .notch])
        #expect(PillSkinKind.notch.pickerKind == .notch)
        #expect(!PillSkinKind.notch.hasGlassSwitch && PillSkinKind.notch.usesTextFont && !PillSkinKind.notch.hasReadoutColour)
    }

    @Test func itWearsTheDarkClassicCardAndIgnoresTheSizeSetting() {
        #expect(PillSkinKind.notch.cardStyle == .classic)
        for size in PillSize.allCases {
            #expect(PillSkinKind.notch.scale(for: size, visibleWidth: 3000) == .small)
        }
        #expect(PillSkinKind.classic.scale(for: .large, visibleWidth: 0) == .large)
        #expect(PillGeometry.panelSize(for: .notch, scale: .large) == NotchPillLayout.panelSize)
        #expect(PillGeometry.panelSize(for: .classic, scale: .large) == PillGeometry.panelSize(for: .large))
    }

    @Test func theFactoryBuildsItAndTheSettingsStillDrawsIt() throws {
        _ = NSApplication.shared
        FontRegistry.registerBundledFonts()
        let frame = NSRect(origin: .zero, size: NotchPillLayout.panelSize)
        #expect(try PillSkinFactory.make(.notch, frame: frame, scale: .small) is NotchPillView)
        for wallpaper in PreviewWallpaper.allCases {
            let image = try #require(SettingsPillImage.make(skin: .notch, size: .large, wallpaper: wallpaper))
            #expect(image.size.width == PreviewFit.canvas.width)
            #expect(PillTileImage.image(skin: .notch, readout: .default, wallpaper: wallpaper) != nil)
        }
    }

    @Test func theCaptionSaysSizeAndPositionDoNotApply() {
        #expect(PreviewFit.notchCaption(scale: 1).contains("notch"))
        #expect(PreviewFit.notchCaption(scale: 0.8).hasSuffix("Shown at 80% to fit."))
    }

    @Test func choosingItSavesAndTellsThePill() {
        let defaults = TestDefaults.make("notch-style")
        var told: [PillSkinKind] = []
        let model = SettingsModel(defaults: defaults, onSkinChanged: { told.append($0) })
        model.setSkin(.notch)
        #expect(model.skin == .notch && told == [.notch])
        #expect(defaults.string(forKey: "pillSkin") == "notch")
        #expect(PillSkinPreference.current(defaults) == .notch)
    }
}

@MainActor
private final class NotchClipboard: ClipboardWriting {
    func write(_ text: String) {}
}

@MainActor
@Suite struct NotchCardOverMessageTests {
    private func rig(screen: PillPlacement.Screen) -> (PillController, DeliveryCardController, DeliveryCardPresenter) {
        _ = NSApplication.shared
        FontRegistry.registerBundledFonts()
        let defaults = TestDefaults.make("notch-card")
        PillSkinPreference.set(.notch, in: defaults)
        let pill = PillController(level: { .silence }, defaults: defaults)
        pill.screensSource = { [screen] }
        pill.pointerSource = { CGPoint(x: 100, y: 100) }
        pill.statusBarThickness = { 24 }
        pill.cardSettle = 0
        pill.primaryButtonDown = { false }
        let cards = DeliveryCardController()
        let presenter = DeliveryCardPresenter(surface: cards, clipboard: NotchClipboard(), clock: FakeClock(start: 0))
        cards.anchor = { [weak pill] in pill?.cardAnchor(keeping: $0) }
        presenter.onCardChange = { [weak pill] card in
            if card?.pillMessage != nil { pill?.hide() }
        }
        return (pill, cards, presenter)
    }

    private let longText = String(repeating: "A long dictated sentence that wraps over several lines of the card. ", count: 8)

    @Test func aPasteFailureCardLeavesTheTabQuietAndSitsUnderIt() throws {
        let (pill, cards, presenter) = rig(screen: notchScreen)
        pill.showProcessing(cancellable: true)
        presenter.present(.pasteFailed("Short text"))
        let pillBottom = pill.panel.frame.minY + pill.skin.bodyFrame.minY
        let faceTop = cards.panel.frame.maxY - 1.5 * CardLayout.shadowMargin
        #expect(pill.state == .hidden)
        #expect(faceTop <= pillBottom - 1.5 * CardLayout.pillGap + 0.5)
        presenter.dismiss()
        pill.hide()
    }

    @Test func aTallCardOnAShortDisplayShrinksIntoTheRoomBelowTheTab() throws {
        let short = PillPlacement.Screen(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 320), visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 288),
            safeAreaTop: 32, auxLeftWidth: 656, auxRightWidth: 656)
        let (pill, cards, presenter) = rig(screen: short)
        pill.showProcessing(cancellable: true)
        presenter.present(.pasteFailed(longText))
        let pillBottom = pill.panel.frame.minY + pill.skin.bodyFrame.minY
        let face = cards.panel.frame.insetBy(dx: 1.5 * CardLayout.shadowMargin, dy: 1.5 * CardLayout.shadowMargin)
        #expect(cards.view.frames?.transcriptScrolls == true)
        #expect(face.minY >= short.visibleFrame.minY - 0.5)
        #expect(face.maxY <= pillBottom - 1.5 * CardLayout.pillGap + 0.5)
        presenter.dismiss()
        pill.hide()
    }
}
