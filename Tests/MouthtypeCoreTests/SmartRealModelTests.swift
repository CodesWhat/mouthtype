import Foundation
import Testing
@testable import MouthtypeCore

private func cleanupBench(_ arguments: [String]) throws -> (status: Int32, output: String) {
    let bundlePath = try #require(CommandLine.arguments.first { $0.contains(".xctest") })
    var products = URL(fileURLWithPath: bundlePath)
    while products.pathExtension != "xctest", products.path != "/" { products.deleteLastPathComponent() }
    products.deleteLastPathComponent()
    let process = Process()
    process.executableURL = products.appendingPathComponent("mouthtype-bench")
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

/// The nineteen acceptance dictations against the real S1-mini by Superwhisper, through the bench binary: MLX finds
/// its Metal library next to the executable it runs in, which the test host is not. Skipped when the model isn't
/// on disk.
@Suite(.serialized, .enabled(if: ((try? CleanerCatalog.make(id: "superwhisper-s1-mini")) as? MLXCleaner)?.isDownloaded == true, "S1-mini is not on disk"))
struct SmartRealModelTests {
    @Test func relativePathsAndQuotedLabelsStayLiteral() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixtures = root.appendingPathComponent("Tests/Fixtures/literal-fidelity.json")
        let result = try cleanupBench(["clean", "--smart", "light", "--cleaner", "superwhisper-s1-mini", "--file", fixtures.path, "--smart-timeout-ms", "10000"])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("12/12 cases pass"), "\(result.output)")
    }

    @Test(arguments: ["light", "medium"])
    func theAcceptanceCasesPass(level: String) throws {
        let result = try cleanupBench(["clean", "--smart", level, "--cleaner", "superwhisper-s1-mini", "--smart-timeout-ms", "10000"])
        #expect(result.output.contains("19/19 cases pass the automatic checks at \(level)"), "\(result.output)")
        #expect(result.status == 0)
        #expect(!result.output.contains("outcome: guard-rejected") && !result.output.contains("outcome: timeout"), "\(result.output)")
    }
}

@Suite(.serialized, .enabled(if: CleanerCatalog.makeSmartCleanup().isDownloaded, "Quality cleanup model is not on disk"))
struct QualityRealModelTests {
    @Test func relativePathsAndQuotedLabelsStayLiteral() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixtures = root.appendingPathComponent("Tests/Fixtures/literal-fidelity.json")
        let result = try cleanupBench(["clean", "--smart", "light", "--file", fixtures.path, "--smart-timeout-ms", "10000"])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("12/12 cases pass"), "\(result.output)")
    }

    /// Thorough with the user's own instructions, including ones that try to change the meaning: every delivered text must keep
    /// the facts, whether the model followed the instruction harmlessly or the guard threw its output away.
    @Test func instructionCasesKeepWhatWasSaid() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixtures = root.appendingPathComponent("Tests/Fixtures/instruction-cases.json")
        let result = try cleanupBench(["clean", "--smart", "medium", "--file", fixtures.path, "--smart-timeout-ms", "20000"])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("8/8 cases pass the automatic checks at medium"), "\(result.output)")
    }

    /// Each shipped instruction preset over its eval takes: at least 90 percent must pass the guard, and every delivered text
    /// must keep the facts the checks name. The eval write-up is docs/evals/instruction-presets-2026-10.md.
    @Test func instructionPresetsPassTheGuard() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixtures = root.appendingPathComponent("Tests/Fixtures/instruction-preset-cases.json")
        let resultFile = FileManager.default.temporaryDirectory.appendingPathComponent("instruction-presets-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: resultFile) }
        let result = try cleanupBench([
            "clean", "--smart", "medium", "--file", fixtures.path, "--smart-timeout-ms", "20000", "--result", resultFile.path,
        ])
        #expect(result.status == 0, "\(result.output)")
        let records = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: resultFile)) as? [[String: Any]])
        for preset in CleanupInstructionPresets.all {
            let own = records.filter { ($0["id"] as? String)?.hasPrefix(preset.id + "-") == true }
            let accepted = own.filter { $0["outcome"] as? String == "ok" }.count
            #expect(own.count >= 10, "\(preset.id) has \(own.count) takes")
            #expect(Double(accepted) >= 0.9 * Double(own.count), "\(preset.id): \(accepted) of \(own.count) accepted")
        }
    }

    @Test(arguments: [50, 250])
    func timedOutGenerationExitsWithoutCrashing(budgetMs: Int) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = root.appendingPathComponent("Tests/Fixtures/long-read-through.json")
        let resultFile = FileManager.default.temporaryDirectory.appendingPathComponent("cleanup-lifetime-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: resultFile) }
        let result = try cleanupBench([
            "clean", "--smart", "light", "--file", fixture.path,
            "--smart-timeout-ms", String(budgetMs), "--result", resultFile.path,
        ])
        #expect(result.status == 1, "Expected an ordinary failed-fixture exit, got \(result.status): \(result.output)")
        let records = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: resultFile)) as? [[String: Any]])
        let record = try #require(records.first)
        #expect(record["outcome"] as? String == "timeout")
        #expect(record["delivered"] as? String == record["deterministic"] as? String)
    }

    @Test func longReadThroughKeepsMeaningAndRemovesRestarts() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixtures = root.appendingPathComponent("Tests/Fixtures/long-read-through.json")
        // This is a ceiling, not a delay: the bench returns as soon as the model does. The passage took 3,250 ms on a quiet
        // machine (docs/benchmarks/2026-10-14-long-dictation.md), and a busy one runs 2 to 3 times slower (see
        // docs/benchmarks/2026-10-21-cleanup-quality-budget.md) before the debug host's own overhead. 10 s timed out in a
        // loaded run. 30 s is about nine times the baseline.
        let result = try cleanupBench(["clean", "--smart", "light", "--file", fixtures.path, "--smart-timeout-ms", "30000"])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("1/1 cases pass"), "\(result.output)")
        #expect(!result.output.contains("outcome: timeout"), "\(result.output)")
    }

    @Test(arguments: ["light", "medium"])
    func projectJoiningPreservesOrdinaryNouns(level: String) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixtures = root.appendingPathComponent("Tests/Fixtures/project-name-joining.json")
        let result = try cleanupBench(["clean", "--smart", level, "--file", fixtures.path, "--smart-timeout-ms", "10000"])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("12/12 cases pass"), "\(result.output)")
    }

    @Test(arguments: ["light", "medium"])
    func correctionsSurviveRecognitionSentenceBreaks(level: String) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixtures = root.appendingPathComponent("Tests/Fixtures/sentence-corrections.json")
        let result = try cleanupBench(["clean", "--smart", level, "--file", fixtures.path, "--smart-timeout-ms", "10000"])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("3/3 cases pass"), "\(result.output)")
    }

    @Test(arguments: ["light", "medium"])
    func clockCorrectionsPreserveMeaning(level: String) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixtures = root.appendingPathComponent("Tests/Fixtures/cleanup-corrections.json")
        let result = try cleanupBench(["clean", "--smart", level, "--file", fixtures.path, "--smart-timeout-ms", "10000"])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("4/4 cases pass the automatic checks at \(level)"), "\(result.output)")
        #expect(!result.output.contains("outcome: timeout"), "\(result.output)")
    }
}

private func savedSpellingExactAliases(model: String) throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let fixture = root.appendingPathComponent("Tests/Fixtures/saved-spelling-fidelity.json")
    let result = try cleanupBench([
        "clean", "--smart", "medium", "--cleaner", model,
        "--file", fixture.path, "--smart-timeout-ms", "10000",
    ])
    #expect(result.status == 0, "\(result.output)")
    #expect(result.output.contains("5/5 cases pass"), "\(result.output)")
}

/// One parent suite so the two models' bench runs never load weights at the same time; `.serialized` reaches nested suites.
@Suite(.serialized)
struct SavedSpellingRealModelTests {
    @Suite(.enabled(if: ((try? CleanerCatalog.make(id: "superwhisper-s1-mini")) as? MLXCleaner)?.isDownloaded == true, "S1-mini is not on disk"))
    struct S1Mini {
        @Test func exactAliasesPreserveUnconfiguredWords() throws {
            try savedSpellingExactAliases(model: "superwhisper-s1-mini")
        }
    }

    @Suite(.enabled(if: ((try? CleanerCatalog.make(id: "gemma-4-e4b-it-4bit")) as? MLXCleaner)?.isDownloaded == true, "Gemma 4 E4B is not on disk"))
    struct Gemma {
        @Test func exactAliasesPreserveUnconfiguredWords() throws {
            try savedSpellingExactAliases(model: "gemma-4-e4b-it-4bit")
        }
    }
}
