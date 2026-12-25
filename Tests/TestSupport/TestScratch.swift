import Foundation

/// One folder per test process for everything a test would otherwise leave behind, removed as the process exits, so a
/// failed test cleans up too. scripts/swift-test.sh points `MOUTHTYPE_TEST_SCRATCH` at its own folder, which also covers a
/// run that crashes or is killed.
public enum TestScratch {
    /// A new path in the folder. Nothing is created there.
    public static func folder(_ prefix: String) -> URL {
        scratchRoot.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    }

    /// The same for a file.
    public static func file(_ prefix: String, extension suffix: String) -> URL {
        scratchRoot.appendingPathComponent("\(prefix)-\(UUID().uuidString).\(suffix)")
    }
}

/// Preferences for tests. A suite with a plain name leaves a file in ~/Library/Preferences, even after its domain is
/// removed. A suite named by an absolute path keeps its file at that path, so these all live in the scratch folder.
public enum TestDefaults {
    /// A suite name of its own.
    public static func name(_ prefix: String = "defaults") -> String {
        scratchRoot.appendingPathComponent("\(prefix)-\(UUID().uuidString)").path(percentEncoded: false)
    }

    /// Opens, or reopens, a suite that `name` made.
    public static func suite(_ name: String) -> UserDefaults? {
        precondition(name.hasPrefix(scratchRoot.path(percentEncoded: false)), "Make the suite name with TestDefaults.name")
        return UserDefaults(suiteName: name)
    }

    /// A suite of its own, for a test that never needs its name.
    public static func make(_ prefix: String = "defaults") -> UserDefaults {
        suite(name(prefix))!
    }
}

private let scratchRoot: URL = {
    let parent =
        ProcessInfo.processInfo.environment["MOUTHTYPE_TEST_SCRATCH"]
        .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        ?? FileManager.default.temporaryDirectory
    let root = parent.appendingPathComponent("mouthtype-tests-\(UUID().uuidString)", isDirectory: true)
    // The preferences daemon writes into this folder, so it has to exist before the first suite does.
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    atexit { try? FileManager.default.removeItem(at: scratchRoot) }
    return root
}()
