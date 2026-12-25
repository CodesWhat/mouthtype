import AppKit
import Carbon.HIToolbox

/// What holds a system-wide key: `GlobalShortcuts` in the app, a fake in tests.
@MainActor
protocol HotKeyRegistering: AnyObject {
    /// False when the system refused the combination (another app holds it).
    func register(_ shortcut: GlobalShortcuts.Shortcut, action: @escaping @MainActor () -> Void, release: (@MainActor () -> Void)?) -> Bool
    func unregisterAll()
}

/// System-wide key shortcuts through Carbon `RegisterEventHotKey`, which needs no extra permissions.
@MainActor
final class GlobalShortcuts: HotKeyRegistering {
    struct Shortcut: Equatable {
        var keyCode: Int
        var modifiers: Int

        static let pause = Shortcut(keyCode: kVK_ANSI_P, modifiers: cmdKey | controlKey)
        static let pasteLast = Shortcut(keyCode: kVK_ANSI_V, modifiers: cmdKey | controlKey)
        static let copyLast = Shortcut(keyCode: kVK_ANSI_C, modifiers: cmdKey | controlKey)
    }

    typealias Register = @MainActor (Shortcut, EventHotKeyID) -> (OSStatus, EventHotKeyRef?)
    typealias Unregister = @MainActor (EventHotKeyRef) -> Void

    /// Each instance needs its own: every handler sees every hot key, and ids count from 1 in each.
    private let signature: OSType
    private let registerKey: Register
    private let unregisterKey: Unregister
    private var actions: [UInt32: @MainActor () -> Void] = [:]
    private var releaseActions: [UInt32: @MainActor () -> Void] = [:]
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var pauseID: UInt32?
    private var handler: EventHandlerRef?
    private var nextID: UInt32 = 1

    init(
        signature: OSType = 0x4D54_5950,  // 'MTYP'
        register: @escaping Register = { shortcut, id in
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                UInt32(shortcut.keyCode), UInt32(shortcut.modifiers), id, GetApplicationEventTarget(), 0, &ref)
            return (status, ref)
        },
        unregister: @escaping Unregister = { UnregisterEventHotKey($0) }
    ) {
        self.signature = signature
        registerKey = register
        unregisterKey = unregister
    }

    /// False when the system refused the combination (another app holds it).
    @discardableResult
    func register(
        _ shortcut: Shortcut, action: @escaping @MainActor () -> Void, release: (@MainActor () -> Void)? = nil
    ) -> Bool {
        installHandlerIfNeeded()
        let id = nextID
        let (status, ref) = registerKey(shortcut, EventHotKeyID(signature: signature, id: id))
        guard status == noErr, let ref else {
            Log.app.error("global shortcut \(shortcut.keyCode, privacy: .public) not registered: \(status, privacy: .public)")
            return false
        }
        nextID += 1
        refs[id] = ref
        actions[id] = action
        releaseActions[id] = release
        return true
    }

    func setPauseAction(_ action: (@MainActor () -> Void)?) {
        if let id = pauseID {
            if let action {
                actions[id] = action
                return
            }
            if let ref = refs.removeValue(forKey: id) { unregisterKey(ref) }
            actions[id] = nil
            pauseID = nil
        } else if let action {
            let id = nextID
            if register(.pause, action: action) { pauseID = id }
        }
    }

    func unregisterAll() {
        refs.values.forEach { unregisterKey($0) }
        refs = [:]
        pauseID = nil
        actions = [:]
        releaseActions = [:]
        if let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
    }

    /// False for a hot key another instance registered.
    fileprivate func fire(_ id: EventHotKeyID, released: Bool) -> Bool {
        guard id.signature == signature else { return false }
        (released ? releaseActions : actions)[id.id]?()
        return true
    }

    private func installHandlerIfNeeded() {
        guard handler == nil else { return }
        let specs = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        InstallEventHandler(
            GetApplicationEventTarget(), hotKeyCallback, specs.count, specs, Unmanaged.passUnretained(self).toOpaque(), &handler
        )
    }
}

private let hotKeyCallback: EventHandlerUPP = { _, event, userData in
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
    var id = EventHotKeyID()
    let status = GetEventParameter(
        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
        MemoryLayout<EventHotKeyID>.size, nil, &id
    )
    guard status == noErr else { return status }
    let shortcuts = Unmanaged<GlobalShortcuts>.fromOpaque(userData)
    let released = GetEventKind(event) == UInt32(kEventHotKeyReleased)
    let hotKey = id
    let handled = MainActor.assumeIsolated { shortcuts.takeUnretainedValue().fire(hotKey, released: released) }
    return handled ? noErr : OSStatus(eventNotHandledErr)
}
