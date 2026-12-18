import Foundation
import Testing
import MouthtypeCore
@testable import MouthtypeMac

@MainActor
@Suite struct UISmokeTests {
    private let on = [SupportRoot.smokeVariable: "1"]
    private func url(_ text: String) -> URL { URL(string: text)! }

    // MARK: The flag

    @Test func theFlagIsOnlyTheExactValueOne() {
        #expect(UISmoke.isEnabled(environment: on))
        for value in ["0", "", "true", "yes", "11", " 1"] {
            #expect(!UISmoke.isEnabled(environment: [SupportRoot.smokeVariable: value]), "\(value) enabled the smoke hooks")
        }
        #expect(!UISmoke.isEnabled(environment: [:]))
        #expect(!UISmoke.isEnabled(environment: ["OTHER": "1"]))
    }

    @Test func theRealMicrophoneIsOnlyLeftAloneInASmokeRun() {
        #expect(!UISmoke.usesRealMicrophone(environment: on))
        for environment in [[String: String](), [SupportRoot.smokeVariable: "0"], [SupportRoot.smokeVariable: "true"], ["OTHER": "1"]] {
            #expect(UISmoke.usesRealMicrophone(environment: environment), "a normal launch skipped the microphone, environment \(environment)")
        }
    }

    @Test func realInsertionNeedsBothFlagsWithTheExactValueOne() {
        let both = [SupportRoot.smokeVariable: "1", UISmoke.insertVariable: "1"]
        #expect(UISmoke.insertsForReal(environment: both))
        // The insert flag alone does nothing: the smoke flag is what makes any hook live.
        #expect(!UISmoke.insertsForReal(environment: [UISmoke.insertVariable: "1"]))
        #expect(!UISmoke.insertsForReal(environment: on))
        #expect(!UISmoke.insertsForReal(environment: [:]))
        for value in ["0", "", "true", "yes", "11", " 1"] {
            #expect(!UISmoke.insertsForReal(environment: [SupportRoot.smokeVariable: "1", UISmoke.insertVariable: value]), "\(value) enabled real insertion")
            #expect(!UISmoke.insertsForReal(environment: [SupportRoot.smokeVariable: value, UISmoke.insertVariable: "1"]), "\(value) smoke flag enabled real insertion")
        }
    }

    // MARK: The focus

    @Test func theSmokeFocusIsOnlyMadeInASmokeRun() {
        #expect(UISmoke.focus(environment: [:]) == nil)
        #expect(UISmoke.focus(environment: [SupportRoot.smokeVariable: "0"]) == nil)
        #expect(UISmoke.focus(environment: on) != nil)
    }

    @Test func theInsertFlagHandsDeliveryTheRealFocusReader() {
        // Both flags: no stand-in, so the inserter builds its own Accessibility reader.
        #expect(UISmoke.focus(environment: [SupportRoot.smokeVariable: "1", UISmoke.insertVariable: "1"]) == nil)
        // The insert flag without the smoke flag is still no stand-in, and the other values leave the stand-in in place.
        #expect(UISmoke.focus(environment: [UISmoke.insertVariable: "1"]) == nil)
        #expect(UISmoke.focus(environment: [SupportRoot.smokeVariable: "1", UISmoke.insertVariable: "0"]) != nil)
        #expect(UISmoke.focus(environment: [SupportRoot.smokeVariable: "1", UISmoke.insertVariable: "true"]) != nil)
    }

    @Test func theSmokeFocusHasNoFrontmostAppSoDeliveryIsClipboardOnly() throws {
        let focus = try #require(UISmoke.focus(environment: on))
        #expect(focus.snapshot().pid == nil)
        #expect(focus.probe().pid == nil)
        #expect(!focus.isSecureInputEnabled)
        #expect(DeliveryDecision.decide(now: focus.snapshot(), secureInput: false) == .clipboardOnly)
    }

    // MARK: The link

    @Test func onlyTheSmokeDictateLinkIsASmokeLink() {
        #expect(UISmoke.isDictateLink(url("mouthtype://smoke/dictate")))
        #expect(UISmoke.isDictateLink(url("MOUTHTYPE://Smoke/dictate")))
        for other in [
            "mouthtype://smoke", "mouthtype://smoke/", "mouthtype://smoke/dictate/extra", "mouthtype://smoke/other", "mouthtype://dictate",
            "mouthtype://start", "mouthtype://open?page=home", "https://smoke/dictate", "other://smoke/dictate",
        ] {
            #expect(!UISmoke.isDictateLink(url(other)), "\(other) counted as the smoke link")
        }
    }

    @Test func theSmokeLinkIsIgnoredWithoutTheFlag() {
        for environment in [[:], [SupportRoot.smokeVariable: "0"], [SupportRoot.smokeVariable: "true"], [SupportRoot.smokeVariable: ""], ["OTHER": "1"]] {
            var dictated = 0
            let outcome = UISmoke.handle(url("mouthtype://smoke/dictate"), environment: environment, dictate: { dictated += 1 })
            #expect(outcome == .ignored)
            #expect(dictated == 0, "the smoke link dictated without the flag, environment \(environment)")
        }
    }

    @Test func theSmokeLinkDictatesOnceWithTheFlag() {
        var dictated = 0
        let outcome = UISmoke.handle(url("mouthtype://smoke/dictate"), environment: on, dictate: { dictated += 1 })
        #expect(outcome == .performed)
        #expect(dictated == 1)
    }

    @Test func otherLinksAreLeftToTheRouterWhateverTheFlag() {
        for environment in [[String: String](), on] {
            for link in ["mouthtype://start", "mouthtype://stop", "mouthtype://open?page=home", "mouthtype://smoke/nope", "https://example.com"] {
                var dictated = 0
                let outcome = UISmoke.handle(url(link), environment: environment, dictate: { dictated += 1 })
                #expect(outcome == .notSmoke, "\(link) was taken as a smoke link")
                #expect(dictated == 0)
            }
        }
    }

    // MARK: The fakes

    @Test func noFakesWithoutTheFlag() {
        #expect(UISmoke.fakes(environment: [:]) == nil)
        #expect(UISmoke.fakes(environment: [SupportRoot.smokeVariable: "0"]) == nil)
        #expect(UISmoke.fakes(environment: ["OTHER": "1"]) == nil)
    }

    @Test func theFakesAreSubstitutedWithTheFlag() {
        let fakes = UISmoke.fakes(environment: on)
        #expect(fakes?.capture is SmokeCapture)
        #expect(fakes?.engine is SmokeEngine)
    }

    @Test func theFakeCaptureHandsBackSpeechLikeAudioWithoutAMicrophone() async throws {
        let capture = SmokeCapture()
        await #expect(throws: CaptureError.self) { _ = try await capture.stop() }
        try await capture.start(keyDownAtNanos: 0)
        let audio = try await capture.stop()
        #expect(audio.sampleRate == 16_000)
        #expect(audio.samples.count == 32_000)
        #expect(audio.audioMs == 2000)
        #expect(SilenceTrimmer.voicedRange(audio.samples) != nil)
        #expect(AudioFeatures.compute(samples: audio.samples).voicedMs >= TranscriptGuard.minVoicedMs)
        // Stopped means stopped: a second stop has nothing to return.
        await #expect(throws: CaptureError.self) { _ = try await capture.stop() }
    }

    @Test func theFakeEngineIsReadyAndAnswersWithTheFixedTranscript() async throws {
        let engine = SmokeEngine()
        #expect(engine.readiness == .ready)
        #expect(engine.hasPreparedEngine(for: .english))
        let result = try await engine.transcribe(samples: UISmoke.tone(), language: .english)
        #expect(result.text == "Mouthtype smoke test take.")
        #expect(result.text == UISmoke.transcript)
    }
}
