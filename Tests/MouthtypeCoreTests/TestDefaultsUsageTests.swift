import Foundation
import MouthtypeTestSupport
import Testing

@Suite struct TestDefaultsUsageTests {
    /// Test sources that may open a suite themselves. A suite with a plain name leaves a file in ~/Library/Preferences.
    private static let allowed: Set<String> = ["TestSupport/TestScratch.swift"]

    private static let direct = #"(UserDefaults(\.init)?|\.init)\(\s*suiteName:"#

    @Test func testsMakeTheirSuitesWithTestDefaults() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let files = try #require(FileManager.default.enumerator(atPath: tests.path))
        var scanned = 0
        var offenders: [String] = []
        for case let path as String in files where path.hasSuffix(".swift") {
            scanned += 1
            let source = try String(contentsOf: tests.appendingPathComponent(path), encoding: .utf8)
            if !Self.allowed.contains(path), source.range(of: Self.direct, options: .regularExpression) != nil { offenders.append(path) }
        }
        #expect(scanned > 100)
        #expect(offenders.sorted() == [], "Use TestDefaults.make, or TestDefaults.name with TestDefaults.suite")
    }

    @Test func aTestSuiteKeepsItsFileInTheScratchFolder() {
        let name = TestDefaults.name("usage")
        let defaults = TestDefaults.suite(name)
        defaults?.set(true, forKey: "kept")
        defaults?.synchronize()
        #expect(name.hasPrefix("/"))
        #expect(FileManager.default.fileExists(atPath: name + ".plist"))
        #expect(TestDefaults.suite(name)?.bool(forKey: "kept") == true)
    }
}
