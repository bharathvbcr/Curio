import AppKit
import Carbon
import Foundation

/// Global save-clipboard hotkey. Carbon's RegisterEventHotKey needs no Accessibility permission
/// and no extra dependency. Settings can turn it off.
@MainActor
final class MacHotKeyController {
    static let preferenceKey = "mac_desk_hotkey_enabled"
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var onFire: () -> Void = {}

    func configure(enabled: Bool, onFire: @escaping () -> Void) {
        self.onFire = onFire
        unregister()
        guard enabled else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, user in
            guard let user else { return noErr }
            let controller = Unmanaged<MacHotKeyController>.fromOpaque(user).takeUnretainedValue()
            controller.onFire()
            return noErr
        }, 1, &eventType, selfPointer, &handler)
        var hotKeyID = EventHotKeyID(signature: OSType(0x4355_524F), id: 1) // 'CURO'
        RegisterEventHotKey(
            UInt32(kVK_ANSI_V),
            UInt32(cmdKey | optionKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKey
        )
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey); self.hotKey = nil }
        if let handler { RemoveEventHandler(handler); self.handler = nil }
    }
}
