import FluidAudio
import Foundation
import Synchronization
import Testing
@testable import MouthtypeCore

/// Takes `costPerSecond` for each second of audio it is handed and ignores cancellation, like FluidAudio's scoring.
/// Turns "Maia" into "Maya" wherever it hears it.
private struct CostedRescorer: VocabularyRescoring {
    var costPerSecond: Double
    let calls = Calls()

    final class Calls: Sendable {
        let texts = Mutex<[String]>([])
        var count: Int { texts.withLock { $0.count } }
    }

    func rescore(text: String, tokenTimings: [TokenTiming], samples: [Float]) async -> VocabularyRescore? {
        calls.texts.withLock { $0.append(text) }
        let cost = costPerSecond * Double(samples.count) / 16_000
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + cost) { continuation.resume() }
        }
        guard text.contains("Maia") else { return nil }
        return VocabularyRescore(
            text: text.replacingOccurrences(of: "Maia", with: "Maya"), wasModified: true, appliedTerms: ["Maya"])
    }
}

/// Answers its first `quickCalls` calls at once, like `CostedRescorer`, and takes a second over each one after. The
/// second scales on CI with the limits it has to outlast.
private struct StallingRescorer: VocabularyRescoring {
    var quickCalls: Int
    let calls = CostedRescorer.Calls()

    func rescore(text: String, tokenTimings: [TokenTiming], samples: [Float]) async -> VocabularyRescore? {
        let number = calls.texts.withLock { texts -> Int in
            texts.append(text)
            return texts.count
        }
        if number > quickCalls {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + TextTestSupport.budget(1.0)) { continuation.resume() }
            }
        }
        guard text.contains("Maia") else { return nil }
        return VocabularyRescore(
            text: text.replacingOccurrences(of: "Maia", with: "Maya"), wasModified: true, appliedTerms: ["Maya"])
    }
}

/// Records what each call is handed and changes nothing.
private struct RecordingRescorer: VocabularyRescoring {
    struct Call {
        var startTimes: [Double]
        var endTimes: [Double]
        var firstSample: Float?
        var lastSample: Float?
        var sampleCount: Int
    }

    final class Calls: Sendable {
        let list = Mutex<[Call]>([])
    }

    let calls = Calls()

    func rescore(text: String, tokenTimings: [TokenTiming], samples: [Float]) async -> VocabularyRescore? {
        let call = Call(
            startTimes: tokenTimings.map(\.startTime), endTimes: tokenTimings.map(\.endTime), firstSample: samples.first,
            lastSample: samples.last, sampleCount: samples.count)
        calls.list.withLock { $0.append(call) }
        return nil
    }
}

/// A word every two seconds with a longer pause after every twentieth, and "Maia" every `nameEvery` words.
private struct LongTake {
    var timings: [TokenTiming]
    var text: String
    var samples: [Float]

    init(minutes: Int, nameEvery: Int = 50) {
        let count = minutes * 30
        var words: [String] = []
        var timings: [TokenTiming] = []
        for index in 0..<count {
            let word = index % nameEvery == nameEvery - 1 || index == count - 1 ? "Maia" : "w\(index)"
            let start = Double(index) * 2
            let length = index % 20 == 19 ? 0.2 : 1.6
            words.append(word)
            timings.append(TokenTiming(token: "\u{2581}\(word)", tokenId: index, startTime: start, endTime: start + length, confidence: 0.9))
        }
        self.timings = timings
        text = words.joined(separator: " ")
        samples = [Float](repeating: 0.1, count: minutes * 60 * 16_000)
    }
}

private let maya = VocabularyBias(terms: ["Maya"])

@Suite(.serialized) struct VocabularyBoosterLongTests {
    private func ready(_ booster: VocabularyBooster) async -> VocabularyBooster {
        await booster.setBias(maya)
        await booster.waitUntilSettled()
        return booster
    }

    @Test func aLongFileIsNotHeldToTheShortTakeCap() async {
        let take = LongTake(minutes: 31)
        let rescorer = CostedRescorer(costPerSecond: 0.3 / 1_860)
        let booster = await ready(
            VocabularyBooster(
                timeout: .milliseconds(50), timeoutPerMinute: .zero, timeoutCap: .milliseconds(100),
                prepare: { _, _ in rescorer }, report: { _ in }))
        let boosted = await VocabularyBooster.$rescoringFile.withValue(true) {
            await booster.boost(text: take.text, tokenTimings: take.timings, samples: take.samples)
        }
        #expect(boosted?.text == take.text.replacingOccurrences(of: "Maia", with: "Maya"))
        #expect(boosted?.text.hasSuffix("Maya") == true)
    }

    @Test func theDefaultLimitLeavesHeadroomForATwoHourFile() {
        func limit(_ seconds: Double) -> Duration {
            VocabularyBooster.timeout(
                forAudioSeconds: seconds, floor: VocabularyBooster.defaultTimeout,
                perMinute: VocabularyBooster.defaultTimeoutPerMinute, cap: VocabularyBooster.defaultTimeoutCap, isFile: true)
        }
        // Rescoring 2 hours was measured at 7.3 s.
        #expect(limit(7_200) >= .seconds(22))
        #expect(limit(1_200) == .milliseconds(4_500))
        #expect(limit(1_201) > limit(1_200))
    }

    @Test func aLongTakeIsHeldToATighterLimitThanAFile() {
        func limit(_ seconds: Double, isFile: Bool) -> Duration {
            VocabularyBooster.timeout(
                forAudioSeconds: seconds, floor: VocabularyBooster.defaultTimeout,
                perMinute: VocabularyBooster.defaultTimeoutPerMinute, cap: VocabularyBooster.defaultTimeoutCap, isFile: isFile)
        }
        // Someone is waiting on the paste. Rescoring an hour added about 5 s on an M4 Pro.
        #expect(limit(3_600, isFile: false) == .seconds(8))
        #expect(limit(2_400, isFile: false) == .milliseconds(7_500))
        #expect(limit(3_600, isFile: true) == .milliseconds(19_500))
        #expect(limit(1_200, isFile: true) == limit(1_200, isFile: false))
    }

    @Test func aTakeGivesUpOnSlowRescoringWhereAFileKeepsGoing() async {
        let take = LongTake(minutes: 31)
        let rescorer = CostedRescorer(costPerSecond: 0.4 / 1_860)
        let booster = await ready(
            VocabularyBooster(
                timeout: .milliseconds(50), timeoutPerMinute: .zero, timeoutCap: .milliseconds(100),
                prepare: { _, _ in rescorer }, report: { _ in }))
        // The take stops at its limit, so the name it ends on is never reached.
        let take31 = await booster.boost(text: take.text, tokenTimings: take.timings, samples: take.samples)
        #expect(take31?.text.hasSuffix("Maia") != false)
        try? await Task.sleep(for: TextTestSupport.budget(.milliseconds(600)))
        let boosted = await VocabularyBooster.$rescoringFile.withValue(true) {
            await booster.boost(text: take.text, tokenTimings: take.timings, samples: take.samples)
        }
        #expect(boosted?.text.hasSuffix("Maya") == true)
    }

    @Test func cancellingALongRescoreReturnsSoonAndLeavesTheBoosterFree() async {
        let take = LongTake(minutes: 31)
        let rescorer = CostedRescorer(costPerSecond: 8.0 / 1_860)
        let booster = await ready(
            VocabularyBooster(
                timeout: .seconds(30), timeoutCap: .seconds(30), prepare: { _, _ in rescorer }, report: { _ in }))
        let run = Task { await booster.boost(text: take.text, tokenTimings: take.timings, samples: take.samples) }
        while rescorer.calls.count == 0 { try? await Task.sleep(for: .milliseconds(5)) }
        let clock = ContinuousClock()
        let cancelled = clock.now
        run.cancel()
        let result = await run.value
        #expect(clock.now - cancelled < TextTestSupport.budget(.seconds(2)))
        #expect(result == nil)
        let calls = rescorer.calls.count
        #expect(calls <= 2)
        let next = await booster.boost(
            text: "hi Maia", tokenTimings: [take.timings[0]], samples: [Float](repeating: 0.1, count: 1_600))
        #expect(next?.text == "hi Maya")
        #expect(rescorer.calls.count == calls + 1)
    }

    @Test func aPassedLimitKeepsThePlainTextAndStopsAtTheCurrentBlock() async {
        let take = LongTake(minutes: 31)
        let rescorer = CostedRescorer(costPerSecond: 8.0 / 1_860)
        let booster = await ready(
            VocabularyBooster(
                timeout: .milliseconds(100), timeoutPerMinute: .zero, prepare: { _, _ in rescorer }, report: { _ in }))
        #expect(await booster.boost(text: take.text, tokenTimings: take.timings, samples: take.samples) == nil)
        try? await Task.sleep(for: TextTestSupport.budget(.milliseconds(1_200)))
        #expect(rescorer.calls.count == 1)
        let next = await booster.boost(
            text: "hi Maia", tokenTimings: [take.timings[0]], samples: [Float](repeating: 0.1, count: 1_600))
        #expect(next?.text == "hi Maya")
    }

    @Test func aPassedLimitKeepsTheBlocksAlreadyRescored() async throws {
        let take = LongTake(minutes: 31)
        let rescorer = StallingRescorer(quickCalls: 2)
        let booster = await ready(
            VocabularyBooster(
                timeout: TextTestSupport.budget(.milliseconds(500)), timeoutPerMinute: .zero, prepare: { _, _ in rescorer },
                report: { _ in }))
        let boosted = try #require(await booster.boost(text: take.text, tokenTimings: take.timings, samples: take.samples))
        let blocks = VocabularyBooster.blocks(take.timings, sampleCount: take.samples.count)
        let done = blocks[1].tokens.upperBound
        let words = take.text.split(separator: " ").map(String.init)
        let expected = words.enumerated().map { $0.offset < done && $0.element == "Maia" ? "Maya" : $0.element }
        #expect(boosted.text == expected.joined(separator: " "))
        #expect(boosted.text.contains("Maya") && boosted.text.hasSuffix("Maia"))
        #expect(boosted.appliedTerms == ["Maya"])
        let units = take.timings.map { SubwordUnit(text: $0.token, start: $0.startTime, end: $0.endTime, confidence: $0.confidence) }
        let times = VocabularyBooster.retimed(units, to: boosted)
        #expect(times.map(\.word) == expected)
        #expect(times.map(\.start) == take.timings.map(\.startTime))
    }

    @Test func cancellingAfterABlockStillReturnsNothing() async {
        let take = LongTake(minutes: 31)
        let rescorer = StallingRescorer(quickCalls: 2)
        let booster = await ready(
            VocabularyBooster(timeout: .seconds(30), timeoutCap: .seconds(30), prepare: { _, _ in rescorer }, report: { _ in }))
        let run = Task { await booster.boost(text: take.text, tokenTimings: take.timings, samples: take.samples) }
        while rescorer.calls.count < 3 { try? await Task.sleep(for: .milliseconds(5)) }
        run.cancel()
        #expect(await run.value == nil)
    }

    @Test func aPartialRescoreSaysSoWithoutTheTranscript() {
        let message = VocabularyBooster.partialMessage(
            audioSeconds: 3_600, limit: .seconds(8), elapsed: .seconds(8), done: 12, total: 30)
        #expect(message.contains(VocabularyBoostLogText.timedOut) && message.contains(VocabularyBoostLogText.partial))
        #expect(message.contains("12 of 30"))
    }

    @Test func blocksCoverEveryWordOnTheWindowGridAndCutAtPauses() {
        let take = LongTake(minutes: 31)
        let blocks = VocabularyBooster.blocks(take.timings, sampleCount: take.samples.count)
        #expect(blocks.count > 10)
        #expect(blocks.first?.tokens.lowerBound == 0)
        #expect(blocks.last?.tokens.upperBound == take.timings.count)
        #expect(zip(blocks, blocks.dropFirst()).allSatisfy { $0.tokens.upperBound == $1.tokens.lowerBound })
        // Every twentieth word is followed by the longer pause, so every cut lands after one.
        #expect(blocks.dropFirst().allSatisfy { $0.tokens.lowerBound % 20 == 0 })
        for block in blocks {
            let first = take.timings[block.tokens.lowerBound].startTime
            let last = take.timings[block.tokens.upperBound - 1].endTime
            #expect(block.samples.lowerBound % VocabularyBooster.ctcStrideSamples == 0)
            #expect(Double(block.samples.lowerBound) / 16_000 <= max(0, first - 2.5))
            #expect(Double(block.samples.upperBound) / 16_000 >= min(last + 0.5, 31 * 60))
            #expect(Double(block.samples.count) / 16_000 < VocabularyBooster.blockSeconds * 1.25 + 45)
        }
    }

    /// The engine's times can show no pause after a sentence and a gap inside a name, so a cut goes by the period.
    @Test func aCutPrefersASentenceEndToAGapInsideASentence() {
        var timings: [TokenTiming] = []
        var start = 0.0
        for index in 0..<900 {
            // A gap before every ninth word, none of them next to the sentence ends on every seventh.
            if index % 9 == 4 { start += 0.5 }
            timings.append(TokenTiming(token: "\u{2581}w\(index)", tokenId: index, startTime: start, endTime: start + 1, confidence: 0.9))
            start += 1
            if index % 7 == 6 { timings.append(TokenTiming(token: ".", tokenId: 0, startTime: start - 0.1, endTime: start, confidence: 0.9)) }
        }
        let blocks = VocabularyBooster.blocks(timings, sampleCount: Int(start * 16_000))
        #expect(blocks.count > 4)
        #expect(blocks.dropFirst().allSatisfy { timings[$0.tokens.lowerBound - 1].token == "." })
    }

    @Test func blockResultsReadAndTimeLikeTheWholeTake() async {
        let take = LongTake(minutes: 31)
        let rescorer = CostedRescorer(costPerSecond: 0)
        let whole = take.text.replacingOccurrences(of: "Maia", with: "Maya")
        let boosted = await VocabularyBooster.rescoreInBlocks(
            rescorer, bias: maya, text: take.text, tokenTimings: take.timings, samples: take.samples)
        #expect(boosted?.text == whole)
        #expect(boosted?.appliedTerms == ["Maya"])
        guard let boosted else { return }
        let units = take.timings.map { SubwordUnit(text: $0.token, start: $0.startTime, end: $0.endTime, confidence: $0.confidence) }
        let retimed = VocabularyBooster.retimed(units, to: boosted)
        #expect(retimed == VocabularyBooster.realign(WordAssembly.assemble(units), to: whole))
        #expect(retimed.last?.word == "Maya")
    }

    @Test func eachBlockIsRescoredAgainstItsOwnAudioAndTimes() async throws {
        var take = LongTake(minutes: 31)
        // Each sample is its own position. Float holds these integers exactly well past a 31 minute take.
        take.samples = (0..<take.samples.count).map { Float($0) }
        let recorder = RecordingRescorer()
        _ = await VocabularyBooster.rescoreInBlocks(
            recorder, bias: maya, text: take.text, tokenTimings: take.timings, samples: take.samples)
        let blocks = VocabularyBooster.blocks(take.timings, sampleCount: take.samples.count)
        let calls = recorder.calls.list.withLock { $0 }
        try #require(calls.count == blocks.count && blocks.count > 1)
        let block = blocks[1]
        let call = calls[1]
        let offset = Double(block.samples.lowerBound) / 16_000
        #expect(offset > 0)
        #expect(call.startTimes == take.timings[block.tokens].map { $0.startTime - offset })
        #expect(call.endTimes == take.timings[block.tokens].map { $0.endTime - offset })
        #expect(call.firstSample == Float(block.samples.lowerBound))
        #expect(call.lastSample == Float(block.samples.upperBound - 1))
        #expect(call.sampleCount == block.samples.count)
    }

    @Test func wordTimesThatDoNotSpellTheTranscriptLeaveItPlain() async {
        let take = LongTake(minutes: 31)
        let rescorer = CostedRescorer(costPerSecond: 0)
        let boosted = await VocabularyBooster.rescoreInBlocks(
            rescorer, bias: maya, text: take.text + " extra", tokenTimings: take.timings, samples: take.samples)
        #expect(boosted == nil)
        #expect(rescorer.calls.count == 0)
    }

    @Test(arguments: [
        ("\u{2581}hi", true), (" hi", true), ("\u{2581}(", true), ("hi", false), ("\u{2581}", false), ("\u{2581}.", false),
    ])
    func wordsStartWhereAssemblySaysTheyDo(example: (String, Bool)) {
        #expect(WordAssembly.startsWord(example.0) == example.1)
    }
}
