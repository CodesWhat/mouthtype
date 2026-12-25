import Foundation
import MouthtypeTestSupport
import Testing
@testable import MouthtypeMac

@Suite struct LivePreviewPreferenceTests {
    @Test func previewIsExplicitlyOptInAndPersistsSeparately() throws {
        let name = TestDefaults.name("LivePreviewTests")
        let defaults = try #require(TestDefaults.suite(name))
        defaults.set("preserve", forKey: "unrelated")
        #expect(!LivePreviewPreference.isEnabled(defaults))
        LivePreviewPreference.set(true, in: defaults)
        #expect(LivePreviewPreference.isEnabled(defaults))
        LivePreviewPreference.set(false, in: defaults)
        #expect(!LivePreviewPreference.isEnabled(defaults))
        #expect(defaults.string(forKey: "unrelated") == "preserve")
    }
}
