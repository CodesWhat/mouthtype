import AppKit
import Foundation
import MouthtypeTestSupport
import SwiftUI
import MouthtypeCore
import Testing
@testable import MouthtypeMac

@MainActor @Suite(.serialized) struct MicrophoneRenderTests {
    @Test func functionalInputControlRendersSelectedMissingAndDamagedStates() throws {
        let suite = TestDefaults.name("microphone-render")
        let defaults = try #require(TestDefaults.suite(suite))
        let device = MicrophoneDevice(uid: "usb", name: "USB Microphone", input: .init(sampleRate: 48_000, channels: 1, id: 42))
        for state in ["default", "selected", "missing", "damaged"] {
            defaults.removePersistentDomain(forName: suite)
            if state == "selected" || state == "missing" {
                try PreferredMicrophone.save(.init(uid: device.uid, name: device.name), in: defaults)
            }
            if state == "damaged" { defaults.set(Data("bad".utf8), forKey: PreferredMicrophone.defaultsKey) }
            let model = MicrophoneSettingsModel(defaults: defaults, devices: { state == "missing" ? [] : [device] }, defaultInput: { 42 })
            let view = NSHostingView(
                rootView: MicrophoneSettingsSection(model: model).panelRows(SettingsModel(defaults: defaults, microphone: model)).padding()
                    .frame(width: 590, height: 180).background(Color(nsColor: .textBackgroundColor)))
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 590, height: 180),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .aqua)
            window.contentView = view
            view.setFrameSize(NSSize(width: 590, height: 180))
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            #expect(bitmap.pixelsWide >= 590)
            if let output = ProcessInfo.processInfo.environment["MOUTHTYPE_MICROPHONE_PREVIEWS"] {
                let directory = URL(fileURLWithPath: output)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let data = try #require(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: directory.appendingPathComponent("microphone-\(state).png"))
            }
        }
    }

    @Test func bluetoothReadyRowRendersOnTheMicrophonePage() throws {
        FontRegistry.registerBundledFonts()
        let suite = TestDefaults.name("microphone-render-ready")
        let defaults = try #require(TestDefaults.suite(suite))
        let headset = MicrophoneDevice(uid: "headset", name: "Wireless Headset", input: .init(sampleRate: 16_000, channels: 1, id: 41))
        let builtIn = MicrophoneDevice(uid: "mac", name: "MacBook Pro Microphone", input: .init(sampleRate: 48_000, channels: 1, id: 42))
        let microphone = MicrophoneSettingsModel(
            defaults: defaults, devices: { [headset, builtIn] }, defaultInput: { 41 }, transport: { $0 == 41 ? "bluetooth" : "built-in" })
        microphone.testTake = SetupTestTake(capture: RenderCapture(), engine: RenderEngine(), readLevel: { -40 })
        microphone.setReady(.oneMinute)
        #expect(microphone.showsReadyRow)
        let model = SettingsModel(defaults: defaults, microphone: microphone)
        model.modalPage = .microphone
        for dark in [false, true] {
            let bitmap = try SettingsRender.renderModal(model: model, actions: SettingsActions(), dark: dark)
            #expect(bitmap.pixelsWide >= Int(SettingsModalView.size.width))
            try SettingsRender.save(bitmap, name: "modal-microphone-ready-\(dark ? "dark" : "light")")
        }
    }

    @Test func testMicrophoneRowShowsOnlyWithATestTake() throws {
        FontRegistry.registerBundledFonts()
        let suite = TestDefaults.name("microphone-render-test-row")
        let defaults = try #require(TestDefaults.suite(suite))
        let device = MicrophoneDevice(uid: "usb", name: "USB Microphone", input: .init(sampleRate: 48_000, channels: 1, id: 42))
        let model = MicrophoneSettingsModel(defaults: defaults, devices: { [device] }, defaultInput: { 42 })
        let settings = SettingsModel(defaults: defaults, microphone: model)
        func height() -> CGFloat {
            let section = MicrophoneSettingsSection(model: model).panelRows(settings)
            return NSHostingView(rootView: section.frame(width: 590)).fittingSize.height
        }
        let without = height()
        model.testTake = SetupTestTake(capture: RenderCapture(), engine: RenderEngine(), readLevel: { -40 })
        #expect(height() > without, "the Test microphone row is added when a test take is wired")
    }
}

@MainActor private final class RenderCapture: DictationCapturing {
    func start(keyDownAtNanos: UInt64) async throws {}
    func stop() async throws -> CapturedAudio {
        CapturedAudio(
            samples: [], sampleRate: 16_000, deviceUID: nil, deviceName: "", deviceTransport: "",
            firstSampleMs: 0, firstNonzeroMs: nil, captureStartMs: 0, audioMs: 0)
    }
    func cancel() async {}
}

@MainActor private final class RenderEngine: DictationEngine {
    var readiness: EngineReadiness { .ready }
    func transcribe(samples: [Float], language: DictationLanguageRequest) async throws -> Transcription {
        Transcription(text: "", processingSeconds: 0, engineID: "fake")
    }
    func transcribe(samples: [Float]) async throws -> Transcription { Transcription(text: "", processingSeconds: 0, engineID: "fake") }
    func setVocabularyBias(_ bias: VocabularyBias?) async {}
}
