import AppKit
import Carbon.HIToolbox

/// Register one shortcut with macOS without monitoring users' keystrokes.
@MainActor
final class CommandShortcut {
    private var handler: EventHandlerRef?
    private var registration: EventHotKeyRef?
    private let open: () -> Void
    nonisolated private static let signature: OSType = 0x44445645 // DDVE

    init(open: @escaping () -> Void) {
        self.open = open
    }

    @discardableResult
    func register() -> Bool {
        guard registration == nil else { return true }
        var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let target = GetApplicationEventTarget()
        let installed = InstallEventHandler(target, { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var identity = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &identity)
            guard status == noErr, identity.signature == CommandShortcut.signature, identity.id == 1 else {
                return OSStatus(eventNotHandledErr)
            }
            let shortcut = Unmanaged<CommandShortcut>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor [weak shortcut] in shortcut?.open() }
            return noErr
        }, 1, &kind, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard installed == noErr else { return false }
        let id = EventHotKeyID(signature: Self.signature, id: 1)
        let status = RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey), id, target, 0, &registration)
        if status != noErr { unregister() }
        return status == noErr
    }

    func unregister() {
        if let registration { UnregisterEventHotKey(registration) }
        if let handler { RemoveEventHandler(handler) }
        registration = nil
        handler = nil
    }

    deinit {
        if let registration { UnregisterEventHotKey(registration) }
        if let handler { RemoveEventHandler(handler) }
    }
}
