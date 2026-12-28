import Foundation
import Testing
@testable import MouthtypeMac

@Suite struct AppIconResolverTests {
    @Test func unknownBundleIDFallsBackToNil() {
        #expect(AppIconResolver.shared.icon(bundleIDs: ["com.example.not-installed-\(UUID().uuidString)"]) == nil)
        #expect(AppIconResolver.shared.icon(bundleIDs: []) == nil)
    }

    @Test func installedAppResolvesAndCaches() {
        let first = AppIconResolver.shared.icon(bundleIDs: ["com.apple.finder"])
        #expect(first != nil)
        #expect(AppIconResolver.shared.cachedIcon(bundleIDs: ["com.apple.finder"]) === first)
    }

    @Test func skipsUninstalledIDsAndUsesTheInstalledOne() {
        let missing = "com.example.not-installed-\(UUID().uuidString)"
        let icon = AppIconResolver.shared.icon(bundleIDs: [missing, "com.apple.Safari"])
        #expect(icon != nil)
        #expect(AppIconResolver.shared.cachedIcon(bundleIDs: [missing]) == nil)
    }
}
