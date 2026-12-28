import AppKit
import MouthtypeTestSupport
import Testing
@testable import MouthtypeMac

@MainActor
@Suite struct PillSizeSettingTests {
    typealias L = ClassicPillLayout

    private func defaults() -> UserDefaults {
        TestDefaults.make("pill-size-setting")
    }

    // MARK: Automatic

    @Test func automaticIsLargeFromTwoThousandPointsWide() {
        #expect(PillSize.automatic.resolved(visibleWidth: 1999) == .standard)
        #expect(PillSize.automatic.resolved(visibleWidth: 1999.5) == .standard)
        #expect(PillSize.automatic.resolved(visibleWidth: 2000) == .large)
        #expect(PillSize.automatic.resolved(visibleWidth: 3440) == .large)
        #expect(PillSize.automatic.resolved(visibleWidth: 0) == .standard)
    }

    @Test func eachSizeHasItsFactorAndTitle() {
        #expect(PillScale.small.factor == 1 && PillScale.standard.factor == 1.5 && PillScale.large.factor == 2)
        #expect(PillSize.allCases == [.automatic, .small, .standard, .large])
        #expect(PillSize.allCases.map(\.title) == ["Automatic", "Small", "Standard", "Large"])
    }

    @Test func aStoredStandardIsStillStandardAndNowDrawsBigger() throws {
        let preferences = defaults()
        preferences.set("standard", forKey: "pillSize")
        #expect(PillSizePreference.current(preferences) == .standard)
        #expect(PillSizePreference.current(preferences).resolved(visibleWidth: 1280).factor == 1.5)
    }

    @Test func anExplicitSizeIgnoresTheScreen() {
        for width in [CGFloat(0), 1999, 2000, 5120] {
            #expect(PillSize.small.resolved(visibleWidth: width) == .small)
            #expect(PillSize.standard.resolved(visibleWidth: width) == .standard)
            #expect(PillSize.large.resolved(visibleWidth: width) == .large)
        }
    }

    @Test func automaticIsTheDefaultAndTheScreenIsThePointersScreen() {
        #expect(PillSizePreference.current(defaults()) == .automatic)
        let small = PillPlacement.Screen(frame: CGRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame: CGRect(x: 0, y: 70, width: 1512, height: 880))
        let wide = PillPlacement.Screen(frame: CGRect(x: 1512, y: 0, width: 3440, height: 1440), visibleFrame: CGRect(x: 1512, y: 0, width: 3440, height: 1400))
        let onWide = PillPlacement.screen(pointer: CGPoint(x: 2000, y: 500), screens: [small, wide])
        let onSmall = PillPlacement.screen(pointer: CGPoint(x: 100, y: 500), screens: [small, wide])
        #expect(onWide == wide && onSmall == small)
        #expect(PillPlacement.screen(pointer: CGPoint(x: -5000, y: 0), screens: [small, wide]) == small)
        #expect(PillPlacement.screen(pointer: .zero, screens: []) == nil)
        #expect(PillSize.automatic.resolved(visibleWidth: onWide?.visibleFrame.width ?? 0) == .large)
        #expect(PillSize.automatic.resolved(visibleWidth: onSmall?.visibleFrame.width ?? 0) == .standard)
    }

    @Test func theLargePanelGrowsWithThePill() {
        let small = PillGeometry.panelSize(for: .small)
        let large = PillGeometry.panelSize(for: .large)
        #expect(small == PillGeometry.panelSize && small == CGSize(width: 368, height: 200))
        #expect(PillGeometry.panelSize(for: .standard) == CGSize(width: 528, height: 280))
        #expect(large == CGSize(width: 688, height: 360))
    }

    // MARK: Hi-Fi

    @Test func eachHiFiSizeLoadsItsOwnArtAtItsExactSize() throws {
        let cases: [(PillScale, Int, Int, Int)] = [(.small, 146, 32, 11), (.standard, 219, 48, 17), (.large, 292, 64, 23)]
        for (scale, width, height, cap) in cases {
            let assets = try PillAssets.loadHiFi(scale)
            #expect(assets.layout.size == PillLayout.Size(w: width, h: height), "\(scale)")
            #expect(assets.chassis.width == width && assets.chassis.height == height)
            #expect(assets.sprites["cancel"]?.width == cap && assets.sprites["stop"]?.height == cap)
            for (name, sprite) in assets.layout.sprites {
                #expect(assets.sprites[name]?.width == sprite.w && assets.sprites[name]?.height == sprite.h, "\(scale) \(name)")
            }
            let frame = NSRect(origin: .zero, size: PillGeometry.panelSize(for: scale))
            let view = try #require(try PillSkinFactory.make(.hifi, frame: frame, scale: scale) as? HiFiPillView)
            #expect(view.pillSize == CGSize(width: width, height: height))
        }
    }

    /// One art pixel is one point, so a frame on a whole point is on a whole device pixel at 1x and at 2x.
    @Test(arguments: [PillScale.small, .standard, .large], [CGFloat(1), 2])
    func everyHiFiFrameLandsOnWholeDevicePixels(scale: PillScale, backing: CGFloat) throws {
        let frame = NSRect(origin: .zero, size: PillGeometry.panelSize(for: scale))
        let view = try #require(try PillSkinFactory.make(.hifi, frame: frame, scale: scale) as? HiFiPillView)
        func check(_ layer: CALayer, _ state: String) {
            if !layer.isHidden {
                for value in [layer.frame.minX, layer.frame.minY, layer.frame.width, layer.frame.height] {
                    #expect((value * backing) == (value * backing).rounded(), "\(state) \(layer.frame)")
                }
                // A sprite is shown at its own size, one art pixel per point.
                if let contents = layer.contents, layer.bounds.width > 0, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID {
                    let image = contents as! CGImage
                    #expect(layer.bounds.width == CGFloat(image.width) || layer.bounds.height == CGFloat(image.height), "\(state)")
                }
            }
            layer.sublayers?.forEach { check($0, state) }
        }
        view.showRecording(locked: true)
        view.showFractions([1, 0.5, 1, 0.5, 1, 0.5, 1, 0.5, 1, 0.5])
        view.setElapsed(7)
        check(view.container, "recording")
        view.setPaused(true)
        check(view.container, "paused")
        view.setPaused(false)
        view.reduceMotionOverride = false
        view.beginProcessing()
        view.updateProcessing(time: 0.6)
        check(view.container, "processing")
        view.reduceMotionOverride = true
        view.updateProcessing(time: 0.6)
        check(view.container, "working")
        view.showMessage("No mic", isError: true)
        check(view.container, "error")
    }

    @Test func theHiFiPillKeepsItsSizeOnEveryDisplay() throws {
        let preferences = defaults()
        preferences.set("hifi", forKey: "pillSkin")
        preferences.set("standard", forKey: "pillSize")
        let pill = PillController(level: { .silence }, defaults: preferences)
        let backing = Captured<CGFloat>(1)
        pill.screensSource = {
            [
                PillPlacement.Screen(
                    frame: CGRect(x: 0, y: 0, width: 1280, height: 800), visibleFrame: CGRect(x: 0, y: 70, width: 1280, height: 705),
                    backing: backing.value)
            ]
        }
        defer { pill.hide() }
        for next in [CGFloat(1), 2, 1] {
            backing.value = next
            pill.showRecording()
            #expect((pill.skin as? HiFiPillView)?.pillSize == CGSize(width: 219, height: 48))
            pill.hide()
        }
    }

    @Test func theNotchIsTheSameUnderEverySizeSetting() throws {
        for size in PillSize.allCases {
            let preferences = defaults()
            preferences.set("notch", forKey: "pillSkin")
            preferences.set(size.rawValue, forKey: "pillSize")
            let pill = PillController(level: { .silence }, defaults: preferences)
            pill.screensSource = {
                [PillPlacement.Screen(frame: CGRect(x: 0, y: 0, width: 3440, height: 1440), visibleFrame: CGRect(x: 0, y: 0, width: 3440, height: 1415))]
            }
            pill.showHandsFree()
            defer { pill.hide() }
            #expect(pill.pillScale == .small && pill.pillScale.factor == 1)
            #expect(pill.panel.frame.size == NotchPillLayout.panelSize)
            #expect(pill.cardAnchor()?.scale == .standard)
            let notch = try #require((pill.skin as? NotchPillView)?.notch)
            #expect(pill.skin.bodyFrame.size == NotchPillLayout.bodySize(.locked, notch: notch, scale: pill.panel.backingScaleFactor))
            #expect(pill.skin.controlFrames.values.allSatisfy { $0.width == NotchPillLayout.controlDiameter })
        }
    }

    /// Fractional scales land on whole pixels on a 1x display, not just on a 2x one.
    @Test(arguments: [CGFloat(1), 2])
    func standardGeometryIsOnThePixelGrid(backing: CGFloat) throws {
        func onGrid(_ rect: CGRect) -> Bool {
            [rect.minX, rect.minY, rect.width, rect.height].allSatisfy { ($0 * backing) == ($0 * backing).rounded() }
        }
        let classic = L.Metrics.standard
        let width = L.lockedWidth(scale: backing, metrics: classic)
        let capsule = L.capsuleFrame(
            width: width, height: classic.height, bounds: PillGeometry.panelSize(for: .standard), bottomMargin: 20, scale: backing)
        let heights = [CGFloat](repeating: L.barHeightRange(scale: backing, metrics: classic).upperBound, count: 10)
        #expect(L.barFrames(capsule: capsule, heights: heights, scale: backing, metrics: classic).allSatisfy(onGrid))
        #expect(L.controlFrames(capsule: capsule, metrics: classic, scale: backing).values.allSatisfy(onGrid))
        let matrix = MatrixPillLayout.Metrics.standard
        for index in 0..<10 {
            #expect(onGrid(MatrixPillLayout.barFrame(index: index, halfRows: 2, x: 43.5, midY: 42.5, metrics: matrix, scale: backing)))
            #expect(onGrid(MatrixPillLayout.dotFrame(column: index, row: 3, x: 43.5, midY: 42.5, metrics: matrix, scale: backing)))
        }
        let card = CardLayout.make(
            .init(
                titleTextHeight: 23, transcriptTextHeight: 27, transcriptLineHeight: 27,
                buttonLabelWidths: [45], hasCountdown: true
            ), scale: .standard, backing: backing)
        #expect(card.size.width == 336)
        #expect(([card.header, card.dismiss] + card.buttons + [card.transcript, card.ring].compactMap { $0 }).allSatisfy(onGrid))
    }

    // MARK: Migration

    @Test func theOldHiFiKeyBecomesStandardOrLarge() {
        for (legacy, size) in [(1, PillSize.standard), (2, .large)] {
            let preferences = defaults()
            preferences.set(legacy, forKey: "hiFiPillSize")
            #expect(PillSizePreference.current(preferences) == size)
        }
    }

    @Test func aSavedLargeHiFiSizeBecomesTheLargePillAndTheOldKeyGoes() {
        let preferences = defaults()
        preferences.set(2, forKey: "hiFiPillSize")
        #expect(PillSizePreference.current(preferences) == .large)
        #expect(preferences.string(forKey: "pillSize") == "large")
        #expect(preferences.object(forKey: "hiFiPillSize") == nil)
    }

    @Test func anExplicitStandardHiFiSizeStaysStandard() {
        let preferences = defaults()
        preferences.set(1, forKey: "hiFiPillSize")
        #expect(PillSizePreference.current(preferences) == .standard)
        #expect(preferences.string(forKey: "pillSize") == "standard")
        #expect(preferences.object(forKey: "hiFiPillSize") == nil)
    }

    @Test func anythingElseSavedBecomesAutomaticAndTheOldKeyGoes() {
        for legacy in [0, 3, -2, 99] {
            let preferences = defaults()
            preferences.set(legacy, forKey: "hiFiPillSize")
            #expect(PillSizePreference.current(preferences) == .automatic)
            #expect(preferences.string(forKey: "pillSize") == "automatic")
            #expect(preferences.object(forKey: "hiFiPillSize") == nil)
        }
    }

    @Test func migrationNeverOverwritesAChoiceAlreadyMade() {
        let preferences = defaults()
        preferences.set("standard", forKey: "pillSize")
        preferences.set(2, forKey: "hiFiPillSize")
        #expect(PillSizePreference.current(preferences) == .standard)
        #expect(preferences.object(forKey: "hiFiPillSize") == nil)
    }

    @Test func nothingIsWrittenWhenThereWasNothingToMigrate() {
        let preferences = defaults()
        _ = PillSizePreference.current(preferences)
        #expect(preferences.object(forKey: "pillSize") == nil && preferences.object(forKey: "hiFiPillSize") == nil)
    }

    @Test func settingASizeRemovesAnyLeftoverOldKey() {
        let preferences = defaults()
        preferences.set(2, forKey: "hiFiPillSize")
        PillSizePreference.set(.standard, in: preferences)
        #expect(preferences.object(forKey: "hiFiPillSize") == nil && PillSizePreference.current(preferences) == .standard)
    }

    @Test func aMigratedLargeSizeBuildsTheLargePill() throws {
        let preferences = defaults()
        preferences.set(2, forKey: "hiFiPillSize")
        preferences.set("hifi", forKey: "pillSkin")
        let pill = PillController(level: { .silence }, defaults: preferences)
        #expect(pill.pillScale == .large)
        #expect(try #require(pill.skin as? HiFiPillView).pillSize == CGSize(width: 292, height: 64))
    }

    // MARK: Classic geometry

    @Test func theApprovedClassicMeasurements() {
        let s = L.Metrics.small, m = L.Metrics.standard, l = L.Metrics.large
        #expect([s.height, m.height, l.height] == [28, 42, 56])
        #expect([s.barWidth, m.barWidth, l.barWidth] == [3, 4, 5])
        #expect([s.barPitch, m.barPitch, l.barPitch] == [4, 6, 8])
        #expect([s.maxBarHeight, m.maxBarHeight, l.maxBarHeight] == [15, 22, 29])
        #expect([s.controlDiameter, m.controlDiameter, l.controlDiameter] == [18, 28, 38])
        #expect(m.dotWidth == m.height && m.cornerRadius == 21)
        for scale in [CGFloat(1), 2] {
            #expect([s, m, l].map { L.holdWidth(scale: scale, metrics: $0) } == [57, 86, 115].map { L.evenCeil($0, scale: scale) })
            #expect([s, m, l].map { L.lockedWidth(scale: scale, metrics: $0) } == [103, 156, 209].map { L.evenCeil($0, scale: scale) })
        }
    }

    @Test func classicMessageFacesFollowTheSize() {
        let typography = Typography(choice: .systema)
        for (metrics, head, detail) in [(L.Metrics.small, CGFloat(13), CGFloat(11.5)), (.standard, 18, 14), (.large, 24, 18)] {
            #expect(typography.font(.pillMessage, size: metrics.headlineSize).pointSize == head)
            #expect(typography.font(.pillDetail, size: metrics.detailSize).pointSize == detail)
        }
    }

    @Test func barsStayOnDevicePixelsAtBothBackingScalesAndEverySize() {
        for metrics in [L.Metrics.small, .standard, .large] {
            for scale in [CGFloat(1), 2] {
                let m = L.barMetrics(scale: scale, metrics: metrics)
                let range = L.barHeightRange(scale: scale, metrics: metrics)
                #expect(m.width == metrics.barWidth && m.pitch == metrics.barPitch && range.upperBound == metrics.maxBarHeight)
                #expect(range.lowerBound == m.width)
                for i in 0...20 {
                    let height = L.barHeight(fraction: Float(i) / 20, scale: scale, metrics: metrics)
                    #expect(height * scale == (height * scale).rounded() && range.contains(height))
                }
            }
        }
    }

    @Test func largeCapsulesHoldTheBarsWithDoubledPaddingOnTheGrid() {
        for scale in [CGFloat(1), 2] {
            for mode in [L.Mode.hold, .locked, .processing, .message(width: 200, height: 56)] {
                let px = L.capsuleWidth(mode, scale: scale, metrics: .large) * scale
                #expect(px == px.rounded() && Int(px) % 2 == 0)
            }
            let hold = L.holdWidth(scale: scale, metrics: .large)
            let bars = L.barsSpan(scale: scale, metrics: .large)
            #expect(hold >= bars + 2 * 19 && hold < bars + 2 * 19 + 2)
            #expect(L.capsuleHeight(.hold, metrics: .large) == 56 && L.capsuleHeight(.hold) == 28)
            let capsule = L.capsuleFrame(width: hold, height: 56, bounds: PillGeometry.panelSize(for: .large), bottomMargin: 20, scale: scale)
            let tallest = [CGFloat](repeating: L.barHeightRange(scale: scale, metrics: .large).upperBound, count: 10)
            let frames = L.barFrames(capsule: capsule, heights: tallest, scale: scale, metrics: .large)
            #expect(frames.allSatisfy { capsule.contains($0) })
            #expect(abs((frames.first!.minX - capsule.minX) - (capsule.maxX - frames.last!.maxX)) <= 1 / scale)
            for frame in frames {
                for v in [frame.minX, frame.width, frame.height] { #expect((v * scale) == (v * scale).rounded()) }
            }
            let locked = L.capsuleFrame(width: L.lockedWidth(scale: scale, metrics: .large), height: 56, bounds: PillGeometry.panelSize(for: .large), bottomMargin: 20, scale: scale)
            let controls = L.controlFrames(capsule: locked, metrics: .large)
            #expect(controls[.cancel]?.width == 38 && controls[.stop]?.height == 38)
            #expect(locked.contains(controls[.cancel]!) && locked.contains(controls[.stop]!))
        }
    }

    @Test func largeMessagesWrapAtTheDoubledCapAndUseTheDoubledMinimumHeight() {
        let measure: (String, Bool) -> CGFloat = { text, _ in CGFloat(text.count) * 12 }
        let one = L.messageBlock(headline: "Cancelled", detail: nil, headlineLineHeight: 34, detailLineHeight: 26, scale: 2, metrics: .large, measure: measure)
        #expect(one.height == 56 && one.lines.count == 1 && one.width <= 640 && one.width >= 128)
        let two = L.messageBlock(headline: "Paste failed", detail: "Your text is safe", headlineLineHeight: 34, detailLineHeight: 26, scale: 2, metrics: .large, measure: measure)
        #expect(two.lines.count == 2 && two.height >= 56 + 0 && two.height >= 34 + 26 + 2 + 28)
        let long = L.messageBlock(headline: String(repeating: "word ", count: 40), detail: nil, headlineLineHeight: 34, detailLineHeight: 26, scale: 2, metrics: .large, measure: measure)
        #expect(long.width > 320 && long.width <= 640 && long.lines.count > 1)
        #expect(long.lines.allSatisfy { measure($0.text, false) <= 640 - 64 })
    }

    @Test func theClassicViewBuildsAtEverySizeAndDrawsTheLargePillTwiceAsTall() throws {
        for scale in [PillScale.small, .standard, .large] {
            let frame = NSRect(origin: .zero, size: PillGeometry.panelSize(for: scale))
            let view = ClassicPillView(frame: frame, size: scale)
            view.appear(reduceMotion: true)
            view.showRecording(locked: true)
            let frames = view.controlFrames
            let cancel = try #require(frames[.cancel])
            #expect(cancel.width == L.Metrics(scale).controlDiameter)
            view.showMessage(PillMessage("Cancelled"), overRecording: false)
            #expect(view.messageSize.height == L.Metrics(scale).height)
        }
    }

    @Test func pillControllerSizesPanelAndSkinForTheResolvedScale() throws {
        let preferences = defaults()
        preferences.set("large", forKey: "pillSize")
        let large = PillController(level: { .silence }, defaults: preferences)
        #expect(large.pillScale == .large && large.panel.contentView?.frame.size == PillGeometry.panelSize(for: .large))
        #expect((large.skin as? ClassicPillView)?.pillScale == .large)
        preferences.set("small", forKey: "pillSize")
        large.setSkin(.classic)
        large.showRecording()
        defer { large.hide() }
        #expect(large.pillScale == .small && (large.skin as? ClassicPillView)?.pillScale == .small)
        #expect(large.panel.frame.size == PillGeometry.panelSize)
    }

    // MARK: Delivery card

    @Test func theDismissControlIsAtLeastTheMinimumTarget() {
        for (scale, size) in [(PillScale.small, CGFloat(24)), (.standard, 30), (.large, 40)] {
            let m = CardLayout.Metrics(scale)
            #expect(m.dismiss == size && m.dismiss >= PillHit.minTarget)
            let frames = CardLayout.make(
                .init(titleTextHeight: m.row, transcriptTextHeight: m.line, transcriptLineHeight: m.line, buttonLabelWidths: [30], hasCountdown: false),
                scale: scale)
            #expect(frames.dismiss.size == CGSize(width: size, height: size) && frames.dismiss.minY >= 0)
            #expect(!frames.dismiss.intersects(frames.header))
        }
    }

    @Test func thePillUnderACardSaysTheDetailNotTheHeader() {
        for card in [DeliveryCard.pasteFailed("hello"), .secure("hello"), .nowhere("hello")] {
            let message = card.pillMessage
            #expect(message == PillMessage("Your text is safe", isError: true))
            #expect(message?.headline != card.header)
        }
        #expect(DeliveryCard.recovered("hello").pillMessage == PillMessage("Your text is safe", isError: false))
        #expect(DeliveryCard.notLanded("hello").pillMessage == PillMessage("The field didn't change", isError: true))
        #expect(DeliveryCard.micDisconnected(seconds: 4).pillMessage == PillMessage("4 seconds recorded", isError: true))
        #expect(DeliveryCard.limitWarning(stopsAfter: 1200).pillMessage?.headline == "Recording stops at 20 minutes")
    }

    @Test func aCardWithNothingToAddLeavesThePillQuiet() {
        #expect(DeliveryCard.cancelled().pillMessage == nil)
        #expect(DeliveryCard.rememberSpelling(SpellingPair(heard: "a", corrected: "b")).pillMessage == nil)
    }
}
