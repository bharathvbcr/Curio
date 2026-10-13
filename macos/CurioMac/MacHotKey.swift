import AppKit
import Carbon
import Foundation
import Observation

/// Carbon install / register / remove / unregister. Tests pass a fake; the app uses `MacHotKeyCarbonSystem`.
protocol MacHotKeyCarbon: AnyObject {
    func installEventHandler(userData: UnsafeMutableRawPointer?) -> (status: OSStatus, handler: EventHandlerRef?)
    func removeEventHandler(_ handler: EventHandlerRef) -> OSStatus
    func registerEventHotKey(keyCode: UInt32, modifiers: UInt32, hotKeyID: EventHotKeyID) -> (status: OSStatus, hotKey: EventHotKeyRef?)
    func unregisterEventHotKey(_ hotKey: EventHotKeyRef) -> OSStatus
}

/// The real Carbon calls. No extra status is invented here: the OSStatus is whatever the SDK returns.
final class MacHotKeyCarbonSystem: MacHotKeyCarbon {
    func installEventHandler(userData: UnsafeMutableRawPointer?) -> (status: OSStatus, handler: EventHandlerRef?) {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        var handler: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            macHotKeyCarbonCallback,
            1,
            &eventType,
            userData,
            &handler
        )
        return (status, handler)
    }

    func removeEventHandler(_ handler: EventHandlerRef) -> OSStatus {
        RemoveEventHandler(handler)
    }

    func registerEventHotKey(keyCode: UInt32, modifiers: UInt32, hotKeyID: EventHotKeyID) -> (status: OSStatus, hotKey: EventHotKeyRef?) {
        var hotKey: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKey
        )
        return (status, hotKey)
    }

    func unregisterEventHotKey(_ hotKey: EventHotKeyRef) -> OSStatus {
        UnregisterEventHotKey(hotKey)
    }
}

/// Carbon calls this on its own thread. Retain across the hop so deinit cannot free the controller mid-call.
func macHotKeyCarbonCallback(
    _: EventHandlerCallRef?,
    _: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let userData else { return noErr }
    let controller = Unmanaged<MacHotKeyController>.fromOpaque(userData).retain().takeRetainedValue()
    controller.scheduleFire()
    return noErr
}

/// Carbon refs are not main-actor state: `deinit` has to drop them synchronously, and a handler
/// left installed would call back into freed memory. A failed unregister/remove keeps its ref.
private final class MacHotKeyInstallation: @unchecked Sendable {
    private struct Refs {
        var handler: EventHandlerRef?
        var hotKey: EventHotKeyRef?
        var armed = false
    }

    let carbon: any MacHotKeyCarbon
    private let lock = NSLock()
    private var refs = Refs()

    init(carbon: any MacHotKeyCarbon) {
        self.carbon = carbon
    }

    deinit {
        lock.lock()
        _ = disarmUnlocked()
        lock.unlock()
    }

    var handlerInstalled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return refs.handler != nil
    }

    var hotKey: EventHotKeyRef? {
        lock.lock()
        defer { lock.unlock() }
        return refs.hotKey
    }

    var isArmed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return refs.armed
    }

    func apply(enabled: Bool, userData: UnsafeMutableRawPointer) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if let error = disarmUnlocked() {
            return error
        }
        guard enabled else { return nil }
        return installUnlocked(userData: userData)
    }

    @discardableResult
    func disarm() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return disarmUnlocked()
    }

    private func disarmUnlocked() -> String? {
        var messages: [String] = []
        if let hotKey = refs.hotKey {
            let status = carbon.unregisterEventHotKey(hotKey)
            if status == noErr {
                refs.hotKey = nil
            } else {
                messages.append(Self.message("unregister", status))
            }
        }
        if let handler = refs.handler {
            let status = carbon.removeEventHandler(handler)
            if status == noErr {
                refs.handler = nil
            } else {
                messages.append(Self.message("remove", status))
            }
        }
        if messages.isEmpty {
            refs.armed = false
            return nil
        }
        refs.armed = refs.hotKey != nil || refs.handler != nil
        return messages.joined(separator: " ")
    }

    private func installUnlocked(userData: UnsafeMutableRawPointer) -> String? {
        let installed = carbon.installEventHandler(userData: userData)
        if installed.status != noErr {
            if let handler = installed.handler {
                let removeStatus = carbon.removeEventHandler(handler)
                if removeStatus != noErr {
                    refs.handler = handler
                    refs.armed = true
                    return Self.message("install", installed.status) + " " + Self.message("remove", removeStatus)
                }
            }
            refs.handler = nil
            refs.hotKey = nil
            refs.armed = false
            return Self.message("install", installed.status)
        }
        guard let handler = installed.handler else {
            refs.handler = nil
            refs.hotKey = nil
            refs.armed = false
            return "Couldn’t install the ⌥⌘V shortcut."
        }
        let registered = carbon.registerEventHotKey(
            keyCode: UInt32(kVK_ANSI_V),
            modifiers: UInt32(cmdKey | optionKey),
            hotKeyID: EventHotKeyID(signature: OSType(0x4355_524F), id: 1)
        )
        if registered.status != noErr {
            return abandonFailedRegistration(handler: handler, registered: registered, status: registered.status)
        }
        guard let hotKey = registered.hotKey else {
            return abandonFailedRegistration(handler: handler, registered: registered, status: nil)
        }
        refs.handler = handler
        refs.hotKey = hotKey
        refs.armed = true
        return nil
    }

    /// Register failed, or Carbon returned noErr without a hotkey. Drop the handler. Keep a ref only when its teardown call fails.
    private func abandonFailedRegistration(
        handler: EventHandlerRef,
        registered: (status: OSStatus, hotKey: EventHotKeyRef?),
        status: OSStatus?
    ) -> String? {
        var messages: [String] = []
        if let status {
            messages.append(Self.message("register", status))
        } else {
            messages.append("Couldn’t register the ⌥⌘V shortcut.")
        }
        if let hotKey = registered.hotKey {
            let unregisterStatus = carbon.unregisterEventHotKey(hotKey)
            if unregisterStatus == noErr {
                refs.hotKey = nil
            } else {
                refs.hotKey = hotKey
                messages.append(Self.message("unregister", unregisterStatus))
            }
        } else {
            refs.hotKey = nil
        }
        let removeStatus = carbon.removeEventHandler(handler)
        if removeStatus == noErr {
            refs.handler = nil
        } else {
            refs.handler = handler
            messages.append(Self.message("remove", removeStatus))
        }
        refs.armed = refs.hotKey != nil || refs.handler != nil
        return messages.joined(separator: " ")
    }

    private static func message(_ verb: String, _ status: OSStatus) -> String {
        "Couldn’t \(verb) the ⌥⌘V shortcut (\(status))."
    }
}

/// One controller for the process. The menu-bar extra outlives the desk window, so the window must not own the handler.
@MainActor
@Observable
final class MacHotKeyController {
    static let preferenceKey = "mac_desk_hotkey_enabled"
    static let shared = MacHotKeyController()

    @ObservationIgnored
    private var onFire: () -> Void = {}
    /// Nonisolated so `deinit` can clear Carbon refs without a main-actor hop.
    @ObservationIgnored
    private nonisolated let installation: MacHotKeyInstallation

    private(set) var lastError: String?

    var handlerInstalled: Bool { installation.handlerInstalled }
    var hotKey: EventHotKeyRef? { installation.hotKey }
    /// Stays true when unregister or remove failed and the ref was kept.
    var isArmed: Bool { installation.isArmed }

    init(carbon: any MacHotKeyCarbon = MacHotKeyCarbonSystem()) {
        installation = MacHotKeyInstallation(carbon: carbon)
    }

    /// Desk paste handler. Settings must not call this; `setEnabled` leaves it in place.
    func setOnFire(_ onFire: @escaping () -> Void) {
        self.onFire = onFire
    }

    func setEnabled(_ enabled: Bool) {
        lastError = installation.apply(enabled: enabled, userData: Unmanaged.passUnretained(self).toOpaque())
    }

    func configure(enabled: Bool, onFire: @escaping () -> Void) {
        self.onFire = onFire
        setEnabled(enabled)
    }

    nonisolated func scheduleFire() {
        Task { @MainActor in
            self.onFire()
        }
    }

    deinit {
        installation.disarm()
    }
}
