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
    /// Install failed, but Carbon still returned a handler the controller must remove.
    var handlerDespiteInstallFailure = false
    /// Register failed, but Carbon still returned a hot key the controller must unregister.
    var hotKeyDespiteRegisterFailure = false
    /// Register returned noErr and a nil hot key.
    var nilHotKeyOnSuccess = false
    /// Runs after the register call is recorded, without the fake's lock held.
    var onRegister: (@Sendable () -> Void)?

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
        guard installStatus == noErr else {
            guard handlerDespiteInstallFailure else { return (installStatus, nil) }
            let id = nextID
            nextID += 1
            handlers[id] = userData
            installedUserData = userData
            return (installStatus, EventHandlerRef(bitPattern: id))
        }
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
        let registered: (status: OSStatus, hotKey: EventHotKeyRef?) = {
            lock.lock()
            defer { lock.unlock() }
            calls.append(.register(keyCode: keyCode, modifiers: modifiers, signature: hotKeyID.signature, id: hotKeyID.id))
            if nilHotKeyOnSuccess, registerStatus == noErr {
                return (noErr, nil)
            }
            if registerStatus != noErr {
                guard hotKeyDespiteRegisterFailure else { return (registerStatus, nil) }
                let id = nextID
                nextID += 1
                hotKeys.insert(id)
                return (registerStatus, EventHotKeyRef(bitPattern: id))
            }
            let id = nextID
            nextID += 1
            hotKeys.insert(id)
            return (noErr, EventHotKeyRef(bitPattern: id))
        }()
        onRegister?()
        return registered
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

private final class HotKeyHolder: @unchecked Sendable {
    var controller: MacHotKeyController?
}

private final class LockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func set(_ value: Int) {
        lock.lock()
        self.value = value
        lock.unlock()
    }
    func get() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return value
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

    @Test func registerFailureThenSetEnabledSucceedsWithOneLiveHandler() {
        let carbon = FakeHotKeyCarbon()
        carbon.registerStatus = OSStatus(eventHotKeyExistsErr)
        let controller = MacHotKeyController(carbon: carbon)
        controller.setEnabled(true)
        #expect(controller.handlerInstalled == false)
        #expect(controller.hotKey == nil)
        #expect(controller.isArmed == false)
        #expect(controller.lastError?.contains("\(eventHotKeyExistsErr)") == true)
        #expect(carbon.liveHandlerCount() == 0)
        #expect(carbon.liveHotKeyCount() == 0)

        carbon.registerStatus = noErr
        controller.setEnabled(true)
        #expect(kinds(carbon).map(step) == ["install", "register", "remove", "install", "register"])
        #expect(carbon.liveHandlerCount() == 1)
        #expect(carbon.liveHotKeyCount() == 1)
        #expect(controller.handlerInstalled)
        #expect(controller.hotKey != nil)
        #expect(controller.isArmed)
        #expect(controller.lastError == nil)
    }

    @Test func repeatedRegisterFailureDoesNotAccumulateHandlers() {
        let carbon = FakeHotKeyCarbon()
        carbon.registerStatus = OSStatus(eventHotKeyExistsErr)
        let controller = MacHotKeyController(carbon: carbon)
        controller.setEnabled(true)
        controller.setEnabled(true)
        #expect(kinds(carbon).map(step) == ["install", "register", "remove", "install", "register", "remove"])
        #expect(carbon.liveHandlerCount() == 0)
        #expect(carbon.liveHotKeyCount() == 0)
        #expect(controller.isArmed == false)
        #expect(controller.lastError?.isEmpty == false)
    }

    @Test func registerFailureThatCannotUnregisterKeepsTheHotKeyUntilALaterEnable() {
        let carbon = FakeHotKeyCarbon()
        carbon.registerStatus = OSStatus(eventHotKeyExistsErr)
        carbon.hotKeyDespiteRegisterFailure = true
        carbon.unregisterStatus = OSStatus(101)
        let controller = MacHotKeyController(carbon: carbon)
        controller.setEnabled(true)
        #expect(controller.isArmed)
        #expect(controller.hotKey != nil)
        #expect(controller.handlerInstalled == false)
        #expect(carbon.liveHotKeyCount() == 1)
        #expect(carbon.liveHandlerCount() == 0)
        #expect(controller.lastError?.contains("\(eventHotKeyExistsErr)") == true)
        #expect(controller.lastError?.contains("101") == true)

        carbon.registerStatus = noErr
        carbon.unregisterStatus = noErr
        carbon.hotKeyDespiteRegisterFailure = false
        controller.setEnabled(true)
        #expect(kinds(carbon).map(step) == ["install", "register", "unregister", "remove", "unregister", "install", "register"])
        #expect(carbon.liveHandlerCount() == 1)
        #expect(carbon.liveHotKeyCount() == 1)
        #expect(controller.isArmed)
        #expect(controller.lastError == nil)
    }

    @Test func registerNoErrWithoutAHotKeyLeavesNothingArmed() {
        let carbon = FakeHotKeyCarbon()
        carbon.nilHotKeyOnSuccess = true
        let controller = MacHotKeyController(carbon: carbon)
        controller.setEnabled(true)
        #expect(kinds(carbon).map(step) == ["install", "register", "remove"])
        #expect(controller.handlerInstalled == false)
        #expect(controller.hotKey == nil)
        #expect(controller.isArmed == false)
        #expect(controller.lastError?.contains("register") == true)
        #expect(carbon.liveHandlerCount() == 0)
        #expect(carbon.liveHotKeyCount() == 0)
    }

    @Test func installFailureThatStillReturnsAHandlerRemovesIt() {
        let carbon = FakeHotKeyCarbon()
        carbon.installStatus = OSStatus(eventHandlerAlreadyInstalledErr)
        carbon.handlerDespiteInstallFailure = true
        let controller = MacHotKeyController(carbon: carbon)
        controller.setEnabled(true)
        #expect(kinds(carbon).map(step) == ["install", "remove"])
        #expect(controller.handlerInstalled == false)
        #expect(controller.hotKey == nil)
        #expect(controller.isArmed == false)
        #expect(controller.lastError?.contains("\(eventHandlerAlreadyInstalledErr)") == true)
        #expect(carbon.liveHandlerCount() == 0)
        #expect(carbon.liveHotKeyCount() == 0)
    }

    @Test func installFailureWhoseRemoveFailsStaysArmedUntilTheNextEnable() {
        let carbon = FakeHotKeyCarbon()
        carbon.installStatus = OSStatus(eventHandlerAlreadyInstalledErr)
        carbon.handlerDespiteInstallFailure = true
        carbon.removeStatus = OSStatus(100)
        let controller = MacHotKeyController(carbon: carbon)
        controller.setEnabled(true)
        #expect(controller.isArmed)
        #expect(controller.handlerInstalled)
        #expect(controller.hotKey == nil)
        #expect(carbon.liveHandlerCount() == 1)
        #expect(controller.lastError?.contains("\(eventHandlerAlreadyInstalledErr)") == true)
        #expect(controller.lastError?.contains("100") == true)

        carbon.installStatus = noErr
        carbon.removeStatus = noErr
        carbon.handlerDespiteInstallFailure = false
        controller.setEnabled(true)
        #expect(carbon.liveHandlerCount() == 1)
        #expect(carbon.liveHotKeyCount() == 1)
        #expect(controller.isArmed)
        #expect(controller.handlerInstalled)
        #expect(controller.hotKey != nil)
        #expect(controller.lastError == nil)
    }

    @Test func unregisterFailureOnDisableKeepsTheHotKeyAndTheRetryClearsIt() {
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        controller.setEnabled(true)
        carbon.unregisterStatus = OSStatus(101)
        controller.setEnabled(false)
        #expect(controller.isArmed)
        #expect(controller.hotKey != nil)
        #expect(controller.handlerInstalled == false)
        #expect(controller.lastError?.contains("101") == true)
        #expect(carbon.liveHotKeyCount() == 1)
        #expect(carbon.liveHandlerCount() == 0)
        #expect(kinds(carbon).map(step) == ["install", "register", "unregister", "remove"])

        carbon.unregisterStatus = noErr
        controller.setEnabled(false)
        #expect(kinds(carbon).map(step) == ["install", "register", "unregister", "remove", "unregister"])
        #expect(controller.isArmed == false)
        #expect(controller.hotKey == nil)
        #expect(controller.handlerInstalled == false)
        #expect(controller.lastError == nil)
        #expect(carbon.liveHotKeyCount() == 0)
        #expect(carbon.liveHandlerCount() == 0)
    }

    @Test func removeFailureOnDisableKeepsTheHandlerUntilTheRetry() {
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        controller.setEnabled(true)
        carbon.removeStatus = OSStatus(102)
        controller.setEnabled(false)
        #expect(controller.isArmed)
        #expect(controller.handlerInstalled)
        #expect(controller.hotKey == nil)
        #expect(controller.lastError?.contains("102") == true)
        #expect(carbon.liveHandlerCount() == 1)
        #expect(carbon.liveHotKeyCount() == 0)

        carbon.removeStatus = noErr
        controller.setEnabled(false)
        #expect(kinds(carbon).map(step) == ["install", "register", "unregister", "remove", "remove"])
        #expect(controller.isArmed == false)
        #expect(controller.handlerInstalled == false)
        #expect(controller.hotKey == nil)
        #expect(controller.lastError == nil)
        #expect(carbon.liveHandlerCount() == 0)
    }

    @Test func bothCleanupsFailUntilTheNextDisableClearsBothRefs() {
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        controller.setEnabled(true)
        carbon.unregisterStatus = OSStatus(101)
        carbon.removeStatus = OSStatus(102)
        controller.setEnabled(false)
        #expect(controller.isArmed)
        #expect(controller.hotKey != nil)
        #expect(controller.handlerInstalled)
        #expect(carbon.liveHotKeyCount() == 1)
        #expect(carbon.liveHandlerCount() == 1)
        #expect(controller.lastError?.contains("101") == true)
        #expect(controller.lastError?.contains("102") == true)

        carbon.unregisterStatus = noErr
        carbon.removeStatus = noErr
        controller.setEnabled(false)
        #expect(kinds(carbon).map(step) == ["install", "register", "unregister", "remove", "unregister", "remove"])
        #expect(controller.isArmed == false)
        #expect(controller.hotKey == nil)
        #expect(controller.handlerInstalled == false)
        #expect(controller.lastError == nil)
        #expect(carbon.liveHotKeyCount() == 0)
        #expect(carbon.liveHandlerCount() == 0)
    }

    @Test func setEnabledTrueTwiceLeavesOneLiveHandler() {
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        controller.setEnabled(true)
        controller.setEnabled(true)
        #expect(kinds(carbon).map(step) == ["install", "register", "unregister", "remove", "install", "register"])
        #expect(kinds(carbon).map(step).filter { $0 == "install" }.count == 2)
        #expect(carbon.liveHandlerCount() == 1)
        #expect(carbon.liveHotKeyCount() == 1)
        #expect(controller.handlerInstalled)
        #expect(controller.hotKey != nil)
        #expect(controller.isArmed)
        #expect(controller.lastError == nil)
    }

    @Test func setEnabledWhileUnregisterIsFailingDoesNotStackASecondHotKey() {
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        controller.setEnabled(true)
        carbon.unregisterStatus = OSStatus(101)
        controller.setEnabled(true)
        #expect(kinds(carbon).map(step) == ["install", "register", "unregister", "remove"])
        #expect(carbon.liveHotKeyCount() == 1)
        #expect(carbon.liveHandlerCount() == 0)
        #expect(controller.isArmed)
        #expect(controller.hotKey != nil)
        #expect(controller.handlerInstalled == false)
        #expect(controller.lastError?.contains("101") == true)
    }

    @Test func togglingEnabledManyTimesLeavesASingleHandler() {
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        for _ in 0..<20 {
            controller.setEnabled(true)
            controller.setEnabled(false)
        }
        controller.setEnabled(true)
        #expect(carbon.liveHandlerCount() == 1)
        #expect(carbon.liveHotKeyCount() == 1)
        #expect(controller.isArmed)
        #expect(controller.handlerInstalled)
        #expect(controller.hotKey != nil)
        #expect(controller.lastError == nil)
    }

    @Test func setOnFireAfterSetEnabledIsTheHandlerThatRuns() async throws {
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        let which = LockedInt()
        controller.setOnFire { which.set(1) }
        controller.setEnabled(true)
        controller.setOnFire { which.set(Thread.isMainThread ? 2 : -2) }
        controller.setEnabled(false)
        controller.setEnabled(true)
        let deliveredOnMain = await deliver(carbon, offMain: true)
        #expect(deliveredOnMain == false)
        #expect(try await waitFor { which.get() != 0 })
        #expect(which.get() == 2)
        withExtendedLifetime(controller) {}
    }

    @Test func configureFalseWhenAlreadyOffDoesNotInstall() {
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        controller.configure(enabled: false, onFire: {})
        #expect(kinds(carbon).isEmpty)
        controller.setEnabled(true)
        controller.configure(enabled: false, onFire: {})
        controller.configure(enabled: false, onFire: {})
        #expect(kinds(carbon).map(step) == ["install", "register", "unregister", "remove"])
        #expect(controller.handlerInstalled == false)
        #expect(controller.hotKey == nil)
        #expect(controller.isArmed == false)
        #expect(carbon.liveHandlerCount() == 0)
        #expect(carbon.liveHotKeyCount() == 0)
    }

    @Test func newControllerStaysDisarmedAndDoesNotWriteThePreference() {
        let suite = "curio.hotkey.adversarial"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        #expect(defaults.object(forKey: MacHotKeyController.preferenceKey) == nil)
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        #expect(defaults.object(forKey: MacHotKeyController.preferenceKey) == nil)
        #expect(controller.isArmed == false)
        #expect(controller.handlerInstalled == false)
        #expect(controller.hotKey == nil)
        #expect(kinds(carbon).isEmpty)
        defaults.removePersistentDomain(forName: suite)
        withExtendedLifetime(controller) {}
    }

    @Test func hotkeySwitchesDefaultToOff() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let desk = try String(contentsOf: root.appendingPathComponent("CurioMac/MacDeskView.swift"), encoding: .utf8)
        let settings = try String(contentsOf: root.appendingPathComponent("CurioMac/MacCapture.swift"), encoding: .utf8)
        #expect(desk.contains("@AppStorage(MacHotKeyController.preferenceKey) private var hotkeyEnabled = false"))
        #expect(settings.contains("@AppStorage(MacHotKeyController.preferenceKey) private var hotkey = false"))
    }

    @Test func releasingOffTheMainThreadWhileEnabledUnregisters() async {
        let carbon = FakeHotKeyCarbon()
        let holder = HotKeyHolder()
        holder.controller = MacHotKeyController(carbon: carbon)
        holder.controller?.setEnabled(true)
        #expect(carbon.liveHandlerCount() == 1)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                holder.controller = nil
                continuation.resume()
            }
        }
        #expect(kinds(carbon).map(step) == ["install", "register", "unregister", "remove"])
        #expect(carbon.liveHandlerCount() == 0)
        #expect(carbon.liveHotKeyCount() == 0)
    }

    @Test func scheduleFireThenDroppingTheControllerDoesNotCrash() async throws {
        let carbon = FakeHotKeyCarbon()
        let flag = MainFlag()
        let holder = HotKeyHolder()
        holder.controller = MacHotKeyController(carbon: carbon)
        holder.controller?.setOnFire { flag.set(Thread.isMainThread) }
        holder.controller?.setEnabled(true)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                holder.controller?.scheduleFire()
                holder.controller = nil
                continuation.resume()
            }
        }
        #expect(try await waitFor { flag.get() != nil })
        #expect(flag.get() == true)
        #expect(try await waitFor { carbon.liveHandlerCount() == 0 && carbon.liveHotKeyCount() == 0 })
    }

    @Test func carbonCallbackThenDroppingTheControllerStillFiresOnMain() async throws {
        let carbon = FakeHotKeyCarbon()
        let flag = MainFlag()
        let holder = HotKeyHolder()
        holder.controller = MacHotKeyController(carbon: carbon)
        holder.controller?.setOnFire { flag.set(Thread.isMainThread) }
        holder.controller?.setEnabled(true)
        let deliveredOnMain: Bool = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let onMain = carbon.deliver()
                holder.controller = nil
                continuation.resume(returning: onMain)
            }
        }
        #expect(deliveredOnMain == false)
        #expect(try await waitFor { flag.get() != nil })
        #expect(flag.get() == true)
        #expect(try await waitFor { carbon.liveHandlerCount() == 0 && carbon.liveHotKeyCount() == 0 })
    }

    @Test func callbackDuringRegisterDoesNotDeadlock() async throws {
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        let flag = MainFlag()
        carbon.onRegister = { _ = carbon.deliver() }
        controller.setOnFire { flag.set(Thread.isMainThread) }
        controller.setEnabled(true)
        #expect(carbon.liveHandlerCount() == 1)
        #expect(carbon.liveHotKeyCount() == 1)
        #expect(try await waitFor { flag.get() != nil })
        #expect(flag.get() == true)
        withExtendedLifetime(controller) {}
    }

    @Test func onFireCanDisarmWithoutDeadlock() async throws {
        let carbon = FakeHotKeyCarbon()
        let controller = MacHotKeyController(carbon: carbon)
        let flag = MainFlag()
        controller.setOnFire {
            controller.setEnabled(false)
            flag.set(Thread.isMainThread)
        }
        controller.setEnabled(true)
        let deliveredOnMain = await deliver(carbon, offMain: true)
        #expect(deliveredOnMain == false)
        #expect(try await waitFor { flag.get() != nil })
        #expect(flag.get() == true)
        #expect(controller.isArmed == false)
        #expect(controller.handlerInstalled == false)
        #expect(controller.hotKey == nil)
        #expect(carbon.liveHandlerCount() == 0)
        #expect(carbon.liveHotKeyCount() == 0)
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
