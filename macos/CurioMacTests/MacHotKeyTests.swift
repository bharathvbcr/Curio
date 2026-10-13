import Carbon
import Foundation
import Testing
@testable import Curio

/// Records Carbon traffic. A non-zero status is returned without calling the real hotkey API.
private final class FakeHotKeyCarbon: MacHotKeyCarbon, @unchecked Sendable {
    enum Kind: Equatable {
        case install
        case register(keyCode: UInt32, modifiers: UInt32, signature: OSType, id: UInt32)
        case remove
        case unregister
    }

    private let lock = NSLock()
    private var calls: [Kind] = []
    private var handlers: [UInt: UnsafeMutableRawPointer?] = [:]
    private var hotKeys: Set<UInt> = []
    private var nextID: UInt = 1
    private var installedUserData: UnsafeMutableRawPointer?
    var installStatus: OSStatus = noErr
    var registerStatus: OSStatus = noErr
    var removeStatus: OSStatus = noErr
    var unregisterStatus: OSStatus = noErr

    func snapshot() -> [Kind] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func liveHandlerCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return handlers.count
    }

    func liveHotKeyCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return hotKeys.count
    }

    func installEventHandler(userData: UnsafeMutableRawPointer?) -> (status: OSStatus, handler: EventHandlerRef?) {
        lock.lock()
        defer { lock.unlock() }
        calls.append(.install)
        guard installStatus == noErr else { return (installStatus, nil) }
        let id = nextID
        nextID += 1
        handlers[id] = userData
        installedUserData = userData
        return (noErr, EventHandlerRef(bitPattern: id))
    }

    func removeEventHandler(_ handler: EventHandlerRef) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        calls.append(.remove)
        if removeStatus == noErr {
            handlers.removeValue(forKey: UInt(bitPattern: handler))
            if handlers.isEmpty { installedUserData = nil }
        }
        return removeStatus
    }

    func registerEventHotKey(keyCode: UInt32, modifiers: UInt32, hotKeyID: EventHotKeyID) -> (status: OSStatus, hotKey: EventHotKeyRef?) {
        lock.lock()
        defer { lock.unlock() }
        calls.append(.register(keyCode: keyCode, modifiers: modifiers, signature: hotKeyID.signature, id: hotKeyID.id))
        if registerStatus != noErr {
            return (registerStatus, nil)
        }
        let id = nextID
        nextID += 1
        hotKeys.insert(id)
        return (noErr, EventHotKeyRef(bitPattern: id))
    }

    func unregisterEventHotKey(_ hotKey: EventHotKeyRef) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        calls.append(.unregister)
        if unregisterStatus == noErr {
            hotKeys.remove(UInt(bitPattern: hotKey))
        }
        return unregisterStatus
    }

    /// Invokes the Carbon callback the controller installed. Returns whether this thread was the main thread.
    func deliver() -> Bool {
        let userData: UnsafeMutableRawPointer? = {
            lock.lock()
            defer { lock.unlock() }
            return installedUserData
        }()
        _ = macHotKeyCarbonCallback(nil, nil, userData)
        return Thread.isMainThread
    }
}

private final class MainFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?
    func set(_ value: Bool) {
        lock.lock()
        self.value = value
        lock.unlock()
    }
    func get() -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

@Suite @MainActor struct MacHotKeyTests {
    private func kinds(_ carbon: FakeHotKeyCarbon) -> [FakeHotKeyCarbon.Kind] {
        carbon.snapshot()
    }

    @Test func enablingInstallsAndRegistersOptionCommandV() {
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        controller.configure(enabled: true, onFire: {})
        #expect(kinds(carbon) == [
            .install,
            .register(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(cmdKey | optionKey), signature: 0x4355_524F, id: 1),
        ])
        #expect(controller.handlerInstalled)
        #expect(controller.hotKey != nil)
        #expect(controller.isArmed)
        #expect(controller.lastError == nil)
        #expect(carbon.liveHandlerCount() == 1)
        #expect(carbon.liveHotKeyCount() == 1)
    }

    @Test func disablingUnregistersAndDoesNotRegisterAgain() {
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        controller.configure(enabled: true, onFire: {})
        controller.configure(enabled: false, onFire: {})
        #expect(kinds(carbon) == [
            .install,
            .register(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(cmdKey | optionKey), signature: 0x4355_524F, id: 1),
            .unregister,
            .remove,
        ])
        #expect(controller.handlerInstalled == false)
        #expect(controller.hotKey == nil)
        #expect(controller.isArmed == false)
        #expect(carbon.liveHandlerCount() == 0)
        #expect(carbon.liveHotKeyCount() == 0)
    }

    @Test func disablingWhenAlreadyOffDoesNotInstall() {
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        controller.configure(enabled: false, onFire: {})
        controller.configure(enabled: false, onFire: {})
        #expect(kinds(carbon).isEmpty)
        #expect(controller.handlerInstalled == false)
        #expect(controller.hotKey == nil)
        #expect(controller.isArmed == false)
    }

    @Test func enablingTwiceUnregistersBeforeTheSecondRegister() {
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        controller.configure(enabled: true, onFire: {})
        controller.configure(enabled: true, onFire: {})
        let calls = kinds(carbon)
        #expect(calls.map(step) == ["install", "register", "unregister", "remove", "install", "register"])
        #expect(carbon.liveHandlerCount() == 1)
        #expect(carbon.liveHotKeyCount() == 1)
        #expect(controller.handlerInstalled)
        #expect(controller.hotKey != nil)
    }

    @Test func preferenceFlipTrueFalseTrueRegistersUnregistersThenRegisters() {
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        controller.setEnabled(true)
        controller.setEnabled(false)
        controller.setEnabled(true)
        let registers = kinds(carbon).map(step).filter { $0 == "register" || $0 == "unregister" }
        #expect(registers == ["register", "unregister", "register"])
        #expect(carbon.liveHandlerCount() == 1)
    }

    @Test func setEnabledDoesNotReplaceTheDeskHandler() async throws {
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        let flag = MainFlag()
        controller.setOnFire { flag.set(Thread.isMainThread) }
        controller.setEnabled(true)
        controller.setEnabled(false)
        controller.setEnabled(true)
        let deliveredOnMain = await deliver(carbon, offMain: true)
        #expect(deliveredOnMain == false)
        #expect(try await waitFor { flag.get() != nil })
        #expect(flag.get() == true)
    }

    @Test func registerFailureRemovesTheHandlerAndSetsLastError() {
        let carbon = FakeHotKeyCarbon()
        carbon.registerStatus = OSStatus(eventHotKeyExistsErr)
        let controller = MacHotKeyController(carbon: carbon)
        controller.configure(enabled: true, onFire: {})
        #expect(kinds(carbon).map(step) == ["install", "register", "remove"])
        #expect(controller.handlerInstalled == false)
        #expect(controller.hotKey == nil)
        #expect(controller.isArmed == false)
        #expect(controller.lastError?.isEmpty == false)
        #expect(controller.lastError?.contains("\(eventHotKeyExistsErr)") == true)
        #expect(carbon.liveHandlerCount() == 0)
        #expect(carbon.liveHotKeyCount() == 0)
    }

    @Test func installFailureDoesNotRegister() {
        let carbon = FakeHotKeyCarbon()
        carbon.installStatus = OSStatus(eventHandlerAlreadyInstalledErr)
        let controller = MacHotKeyController(carbon: carbon)
        controller.configure(enabled: true, onFire: {})
        #expect(kinds(carbon).map(step) == ["install"])
        #expect(controller.handlerInstalled == false)
        #expect(controller.hotKey == nil)
        #expect(controller.isArmed == false)
        #expect(controller.lastError?.contains("\(eventHandlerAlreadyInstalledErr)") == true)
    }

    @Test func removeFailureAfterRegisterFailureKeepsTheHandler() {
        let carbon = FakeHotKeyCarbon()
        carbon.registerStatus = OSStatus(eventHotKeyExistsErr)
        carbon.removeStatus = OSStatus(100)
        let controller = MacHotKeyController(carbon: carbon)
        controller.configure(enabled: true, onFire: {})
        #expect(controller.handlerInstalled)
        #expect(controller.hotKey == nil)
        #expect(controller.isArmed)
        #expect(controller.lastError?.contains("\(eventHotKeyExistsErr)") == true)
        #expect(controller.lastError?.contains("100") == true)
        #expect(carbon.liveHandlerCount() == 1)
    }

    @Test func unregisterFailureKeepsTheHotKeyAndStaysArmed() {
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        controller.configure(enabled: true, onFire: {})
        carbon.unregisterStatus = OSStatus(101)
        controller.setEnabled(false)
        #expect(controller.isArmed)
        #expect(controller.hotKey != nil)
        #expect(controller.lastError?.contains("101") == true)
        #expect(carbon.liveHotKeyCount() == 1)
        carbon.unregisterStatus = noErr
        controller.setEnabled(false)
        #expect(controller.isArmed == false)
        #expect(controller.hotKey == nil)
        #expect(controller.handlerInstalled == false)
        #expect(controller.lastError == nil)
    }

    @Test func releasingAControllerRemovesTheHandler() {
        let carbon = FakeHotKeyCarbon()
        do {
            let controller = MacHotKeyController(carbon: carbon)
            controller.configure(enabled: true, onFire: {})
            #expect(carbon.liveHandlerCount() == 1)
        }
        #expect(kinds(carbon).map(step) == ["install", "register", "unregister", "remove"])
        #expect(carbon.liveHandlerCount() == 0)
        #expect(carbon.liveHotKeyCount() == 0)
    }

    @Test func fireFromABackgroundThreadRunsOnTheMainActor() async throws {
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        let flag = MainFlag()
        controller.configure(enabled: true) { flag.set(Thread.isMainThread) }
        let deliveredOnMain = await deliver(carbon, offMain: true)
        #expect(deliveredOnMain == false)
        let finished = try await waitFor { flag.get() != nil }
        #expect(finished)
        #expect(flag.get() == true)
        withExtendedLifetime(controller) {}
    }

    private func step(_ kind: FakeHotKeyCarbon.Kind) -> String {
        switch kind {
        case .install: "install"
        case .register: "register"
        case .remove: "remove"
        case .unregister: "unregister"
        }
    }

    private func deliver(_ carbon: FakeHotKeyCarbon, offMain: Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            let queue = offMain ? DispatchQueue.global(qos: .userInitiated) : DispatchQueue.main
            queue.async {
                continuation.resume(returning: carbon.deliver())
            }
        }
    }

    private func waitFor(_ ready: @MainActor () -> Bool) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(1)
        while clock.now < deadline {
            if ready() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return ready()
    }
}
