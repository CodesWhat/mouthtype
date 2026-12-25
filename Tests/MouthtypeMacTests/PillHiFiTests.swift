import AppKit
import Testing
@testable import MouthtypeMac

/// The Hi-Fi pill's states at each size: what the window shows and what the readout colour tints.
@MainActor
@Suite struct PillHiFiTests {
    private func pill(_ scale: PillScale, readout: PillReadoutColour = .amber) throws -> HiFiPillView {
        _ = NSApplication.shared
        let frame = NSRect(origin: .zero, size: PillGeometry.panelSize(for: scale))
        let view = try #require(try PillSkinFactory.make(.hifi, frame: frame, scale: scale, readout: readout) as? HiFiPillView)
        view.reduceMotionOverride = false
        return view
    }

    /// Whether every solid pixel of `image` is `hex`, and there is at least one.
    private func isTinted(_ image: CGImage?, _ hex: String) throws -> Bool {
        let image = try #require(image)
        let bitmap = NSBitmapImageRep(cgImage: image)
        let wanted = try #require(PillLayout.color(hex: hex).components)
        var solid = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y), color.alphaComponent == 1 else { continue }
                solid += 1
                let got = [color.redComponent, color.greenComponent, color.blueComponent]
                if zip(got, wanted).contains(where: { abs($0 - $1) > 0.02 }) { return false }
            }
        }
        return solid > 0
    }

    @Test func smallDropsThePadlockAndTheClockWhilePaused() throws {
        for scale in [PillScale.small, .standard, .large] {
            let view = try pill(scale)
            view.showRecording(locked: true)
            view.setElapsed(7)
            #expect(view.showsPadlock == (scale != .small) && view.clockFit != nil)
            view.setPaused(true)
            #expect(view.windowWord == "PAUSED" && !view.showsPadlock && !view.showsLED)
            #expect((view.clockFit == nil) == (scale == .small))
            // A level or a second arriving while paused changes neither.
            view.showFractions([1, 1, 1, 1, 1, 1, 1, 1, 1, 1])
            view.setElapsed(7)
            #expect(view.windowWord == "PAUSED" && !view.showsLED)
            view.setPaused(false)
            #expect(view.windowWord == nil && view.showsPadlock == (scale != .small) && view.clockFit != nil)
        }
    }

    @Test func processingSweepsTheFullHeightWithATrail() throws {
        for scale in [PillScale.small, .standard, .large] {
            let view = try pill(scale)
            view.beginProcessing()
            view.updateProcessing(time: 7 / BarModel.processingStepsPerSecond + 0.01)
            #expect(view.windowWord == nil && view.clockFit == nil)
            for column in 0..<10 {
                let colors = (0..<5).map { view.segmentColor(column: column, row: $0) }
                let lit = (4...7).contains(column)
                #expect(colors.allSatisfy { ($0 != nil) == lit && $0 == colors[0] }, "\(scale) \(column)")
            }
            #expect(view.segmentColor(column: 7, row: 0) != view.segmentColor(column: 6, row: 0))
        }
    }

    @Test func reduceMotionSaysWorkingInsteadOfSweeping() throws {
        for scale in [PillScale.small, .standard, .large] {
            let view = try pill(scale)
            view.reduceMotionOverride = true
            view.beginProcessing()
            view.updateProcessing(time: 0.5)
            #expect(view.windowWord == "WORKING")
            #expect((0..<10).allSatisfy { view.segmentColor(column: $0, row: 0) == nil })
        }
    }

    @Test func anErrorShowsTheWarningSignClearOfItsTextInRed() throws {
        for (scale, gap) in [(PillScale.small, 4), (.standard, 5), (.large, 8)] {
            let view = try pill(scale)
            view.showMessage("No mic", isError: true)
            let frames = try #require(view.warningFrames)
            #expect(frames.text.minX - frames.sign.maxX == CGFloat(gap), "\(scale)")
            view.showMessage("Copied")
            #expect(view.warningFrames == nil)
        }
    }

    @Test(arguments: PillReadoutColour.allCases, [PillScale.small, .standard, .large])
    func theReadoutColourTintsEveryLitPart(colour: PillReadoutColour, scale: PillScale) throws {
        let view = try pill(scale, readout: colour)
        let palette = colour.palette(base: try PillAssets.loadHiFi(scale).layout.colors)
        view.showRecording(locked: true)
        view.showFractions([1, 1, 1, 1, 1, 1, 1, 1, 1, 1])
        view.setElapsed(7)
        for (row, hex) in [palette.normal, palette.normal, palette.normal, palette.hot, palette.peak].enumerated() {
            #expect(view.segmentColor(column: 0, row: row) == PillLayout.color(hex: hex))
        }
        if scale != .small { #expect(try isTinted(view.padlockImage, palette.hot)) }
        #expect(view.textColor == PillLayout.color(hex: palette.text))
        view.showMessage("Copied")
        #expect(view.messageColor == PillLayout.color(hex: palette.text))
    }
}
