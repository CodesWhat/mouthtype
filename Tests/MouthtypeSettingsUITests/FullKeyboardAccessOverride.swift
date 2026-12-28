import AppKit
import ObjectiveC

/// `NSApp.isFullKeyboardAccessEnabled` can't be flipped from a test, and SwiftUI consults it when deciding which controls are Tab stops.
/// The getter is replaced once with one that reports `forced` (falling back to the real value while that is nil).
@MainActor enum FullKeyboardAccessOverride {
    static var forced: Bool? {
        get { value }
        set {
            _ = install
            value = newValue
        }
    }

    private nonisolated(unsafe) static var value: Bool?
    private static let install: Void = {
        let selector = NSSelectorFromString("isFullKeyboardAccessEnabled")
        guard let method = class_getInstanceMethod(NSApplication.self, selector) else { return }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        let original = unsafeBitCast(method_getImplementation(method), to: Getter.self)
        let replacement: @convention(block) (AnyObject) -> Bool = { app in value ?? original(app, selector) }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }()
}
