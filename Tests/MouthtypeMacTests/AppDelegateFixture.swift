import MouthtypeCore
import MouthtypeTestSupport

@testable import MouthtypeMac

extension AppDelegate {
    /// An app delegate whose dictionary, phrases and custom transforms live in the scratch folder, not the user's.
    static func forTesting() -> AppDelegate {
        let folder = TestScratch.folder("app-delegate")
        let delegate = AppDelegate()
        delegate.dictionary = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        delegate.phrases = FilePhrases(url: folder.appendingPathComponent("phrases.json"))
        delegate.customTransformStore = CustomTransformStore(url: folder.appendingPathComponent("custom-transforms.json"))
        return delegate
    }
}
