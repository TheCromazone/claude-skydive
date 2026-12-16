import Carbon.HIToolbox
import Foundation

/// One system-wide shortcut.
@MainActor final class HotKey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: @MainActor () -> Void

    init(_ action: @escaping @MainActor () -> Void) {
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, me in
            guard let me else { return noErr }
            let key = Unmanaged<HotKey>.fromOpaque(me).takeUnretainedValue()
            MainActor.assumeIsolated { key.action() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    /// Returns false when another app already owns the shortcut.
    @discardableResult func set(_ s: Shortcut) -> Bool {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
        return RegisterEventHotKey(UInt32(kVK_Space), UInt32(s.modifiers), EventHotKeyID(signature: 0x53594456, id: 1),
                                   GetApplicationEventTarget(), 0, &ref) == noErr
    }
}
