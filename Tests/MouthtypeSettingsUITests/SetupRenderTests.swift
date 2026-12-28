import AppKit
import AVFoundation
import MouthtypeCore
import MouthtypeTestSupport
import SwiftUI
import Testing
@testable import MouthtypeMac

@MainActor @Suite(.serialized) struct SetupRenderTests {
    @Test func sidebarSecondaryInkHoldsContrastOverBothGradientEnds() throws {
        func rgb(_ colour: NSColor) -> [Double] {
            let c = colour.usingColorSpace(.sRGB) ?? colour
            return [c.redComponent, c.greenComponent, c.blueComponent].map { Double($0) }
        }
        func luminance(_ channels: [Double]) -> Double {
            let lin = channels.map { $0 <= 0.03928 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * lin[0] + 0.7152 * lin[1] + 0.0722 * lin[2]
        }
        for dark in [false, true] {
            let appearance = try #require(NSAppearance(named: dark ? .darkAqua : .aqua))
            var ink: [Double] = [], base: [Double] = [], ends: [(rgb: [Double], alpha: Double)] = []
            appearance.performAsCurrentDrawingAppearance {
                ink = rgb(DesignPalette.NS.sideInk)
                base = rgb(DesignPalette.NS.sideBase)
                ends = [DesignPalette.NS.sideTop, DesignPalette.NS.sideBottom].map {
                    let c = $0.usingColorSpace(.sRGB) ?? $0
                    return (rgb($0), Double(c.alphaComponent))
                }
            }
            for end in ends {
                // Reduce Transparency lays the wash over the opaque base.
                let ground = zip(end.rgb, base).map { end.alpha * $0 + (1 - end.alpha) * $1 }
                let (a, b) = (luminance(ink), luminance(ground))
                #expect((max(a, b) + 0.05) / (min(a, b) + 0.05) >= 4.5)
            }
        }
    }

    private func screen(_ workspace: NotificationCenter = NotificationCenter(), _ distributed: NotificationCenter = NotificationCenter())
        -> ScreenInterruptionObserver
    {
        ScreenInterruptionObserver(workspaceCenter: workspace, distributedCenter: distributed, state: AwakeScreen())
    }

    @Test func theWindowIsResizableWithTheMainWindowsFrame() throws {
        let defaults = TestDefaults.make("SetupRenderTests")
        let model = SetupModel(diagnostics: SettingsDiagnostics(), engine: EngineHost(makeEngine: { _ in SetupRenderEngine() }), defaults: defaults)
        let controller = SetupWindow(model: model, actions: SetupActions(), screen: screen(), visibleFrame: nil)
        let window = try #require(controller.window)
        #expect(window is SetupNSWindow && !(window is SettingsNSWindow))
        #expect(window.title == "Set Up Mouthtype")
        #expect(window.styleMask.contains([.resizable, .fullSizeContentView]))
        #expect(window.titlebarAppearsTransparent)
        #expect(window.contentMinSize == SetupWindow.minimumSize)
        #expect(window.contentRect(forFrameRect: window.frame).size == SetupWindow.contentSize)
        #expect(!window.isVisible)
        #expect(defaults.object(forKey: SetupLaunchPolicy.presentedKey) == nil)
    }

    @Test(arguments: [NSWorkspace.willSleepNotification, Notification.Name("com.apple.screenIsLocked")])
    func sleepAndLockReachTheModel(name: Notification.Name) async throws {
        let defaults = TestDefaults.make("SetupRenderTests")
        let model = SetupModel(diagnostics: SettingsDiagnostics(), engine: EngineHost(makeEngine: { _ in SetupRenderEngine() }), defaults: defaults)
        let workspace = NotificationCenter(), distributed = NotificationCenter()
        let controller = SetupWindow(model: model, actions: SetupActions(), screen: screen(workspace, distributed))
        (name == NSWorkspace.willSleepNotification ? workspace : distributed).post(name: name, object: nil)
        #expect(await awaitCondition { model.screenAway })
        #expect(controller.window?.isVisible == false)
    }

    @Test func pollRunsOnlyWhileTheWindowIsKey() async throws {
        let name = TestDefaults.name("SetupRenderTests")
        let defaults = TestDefaults.suite(name)!
        let host = EngineHost(makeEngine: { _ in SetupRenderEngine() })
        let model = SetupModel(diagnostics: SettingsDiagnostics(), engine: host, defaults: defaults)
        var polls = 0
        var refreshes = 0
        let actions = SetupActions(refresh: { refreshes += 1 }, poll: { polls += 1 })
        let controller = SetupWindow(model: model, actions: actions, pollInterval: 0.02, screen: screen())
        let key = Notification(name: NSWindow.didBecomeKeyNotification)
        #expect(!controller.isPolling)
        controller.windowDidBecomeKey(key)
        #expect(controller.isPolling)
        #expect(refreshes == 1)
        controller.windowDidBecomeKey(key)
        #expect(controller.isPolling)
        await awaitCondition { polls > 0 }
        #expect(polls > 0)
        controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        #expect(!controller.isPolling)
        let stopped = polls
        try await Task.sleep(for: .milliseconds(100))
        #expect(polls == stopped)
        controller.windowDidBecomeKey(key)
        #expect(controller.isPolling)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        #expect(!controller.isPolling)
    }
}

private struct AwakeScreen: ScreenStateReading {
    func sessionIsLocked() -> Bool? { false }
    func displayIsAsleep() -> Bool { false }
}

private struct SetupRenderEngine: Transcriber {
    let id = "parakeet-tdt-v3"
    let displayName = "Render only"
    var fails = false
    func prepare() async throws { if fails { throw CocoaError(.fileReadNoSuchFile) } }
    func transcribe(samples: [Float]) async throws -> Transcription { Transcription(text: "", processingSeconds: 0, engineID: id) }
}
