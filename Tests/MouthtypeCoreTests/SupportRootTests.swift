import Foundation
import Testing
@testable import MouthtypeCore

@Suite struct SupportRootTests {
    @Test func defaultsToApplicationSupport() {
        let expected = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #expect(SupportRoot.url(environment: [:]) == expected)
    }

    @Test func smokeVariableMovesTheRootToATempFolderPerProcess() {
        let root = SupportRoot.url(environment: [SupportRoot.smokeVariable: "1"], processID: 4242)
        #expect(root == FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-ui-smoke-4242", isDirectory: true))
    }

    @Test func onlyOneEnablesIt() {
        let expected = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        for value in ["", "0", "true", "yes"] {
            #expect(SupportRoot.url(environment: [SupportRoot.smokeVariable: value]) == expected)
        }
    }
}
