import Testing
@testable import MouthtypeCore

@Suite struct LongFileSpeechCheckTests {
    private let long = [Float](repeating: 0, count: ParakeetEngine.wholeSpeechCheckSamples + 1)

    @Test func aDictationLengthTakeIsCheckedWhole() async throws {
        var sizes: [Int] = []
        let heard = try await ParakeetEngine.hasSpeech(in: Array(long.dropLast())) {
            sizes.append($0.count)
            return false
        }
        #expect(!heard && sizes == [ParakeetEngine.wholeSpeechCheckSamples])
    }

    @Test func aLongFileIsCheckedInBlocksUntilTheFirstSpeech() async throws {
        var sizes: [Int] = []
        let silent = try await ParakeetEngine.hasSpeech(in: long) {
            sizes.append($0.count)
            return false
        }
        #expect(!silent && sizes.reduce(0, +) == long.count)
        #expect(sizes.dropLast().allSatisfy { $0 == ParakeetEngine.speechCheckBlockSamples } && sizes.last == 1)

        var blocks = 0
        let heard = try await ParakeetEngine.hasSpeech(in: long) { _ in
            blocks += 1
            return blocks == 2
        }
        #expect(heard && blocks == 2)
    }

    @Test func cancellingStopsBetweenBlocks() async {
        let samples = long
        let task = Task {
            var blocks = 0
            do {
                _ = try await ParakeetEngine.hasSpeech(in: samples) { _ in
                    blocks += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                    return false
                }
                return 0
            } catch {
                return blocks
            }
        }
        #expect(await task.value == 1)
    }
}
