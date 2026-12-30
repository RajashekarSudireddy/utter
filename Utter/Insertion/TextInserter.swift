import AppKit
import Carbon.HIToolbox
import os

struct PasteboardSnapshot: Equatable {
    let items: [[String: Data]]
    private let orderedTypes: [[String]]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.items == rhs.items
    }

    init(pasteboard: NSPasteboard) throws {
        let pbItems = pasteboard.pasteboardItems ?? []
        var capturedItems: [[String: Data]] = []
        var capturedOrder: [[String]] = []
        capturedItems.reserveCapacity(pbItems.count)
        capturedOrder.reserveCapacity(pbItems.count)
        for item in pbItems {
            let types = item.types
            var saved: [String: Data] = [:]
            var order: [String] = []
            saved.reserveCapacity(types.count)
            order.reserveCapacity(types.count)
            for type in types {
                if let data = item.data(forType: type) {
                    saved[type.rawValue] = data
                    order.append(type.rawValue)
                }
            }
            if !types.isEmpty && saved.isEmpty {
                throw UtterError.message("The clipboard contains data Utter cannot preserve. Copy the transcript from Utter's menu.")
            }
            capturedItems.append(saved)
            capturedOrder.append(order)
        }
        items = capturedItems
        orderedTypes = capturedOrder
    }

    @discardableResult func restore(to pasteboard: NSPasteboard, ifUnchanged changeCount: Int) -> Bool {
        guard pasteboard.changeCount == changeCount else { return false }
        pasteboard.clearContents()
        let restored = zip(items, orderedTypes).map { types, order in
            let item = NSPasteboardItem()
            for type in order {
                if let data = types[type] {
                    item.setData(data, forType: .init(type))
                }
            }
            return item
        }
        if !restored.isEmpty { pasteboard.writeObjects(restored) }
        return true
    }
}

@MainActor protocol TextInserting {
    func insert(_ text: String, into app: DictationContext, onPaste: () -> Void) async throws
    func waitForPendingRestore() async
}

extension TextInserting {
    func waitForPendingRestore() async {}
}

@MainActor private final class ActivationWaiter {
    private var continuation: CheckedContinuation<Void, Never>?
    private var activated = false

    func markActivated() {
        activated = true
        let pending = continuation
        continuation = nil
        pending?.resume()
    }

    func wait(for step: Duration, isReady: () -> Bool) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if activated || isReady() {
                cont.resume()
                return
            }
            continuation = cont
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: step)
                guard let self, let pending = self.continuation else { return }
                self.continuation = nil
                pending.resume()
            }
        }
    }
}

@MainActor private final class PendingPasteboardRestore {
    let snapshot: PasteboardSnapshot
    let changeCount: Int
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var workItem: DispatchWorkItem?
    private var completed = false

    init(snapshot: PasteboardSnapshot, changeCount: Int) {
        self.snapshot = snapshot
        self.changeCount = changeCount
    }

    func schedule(delay: TimeInterval, pasteboard: NSPasteboard, onFinish: @escaping @MainActor () -> Void) {
        guard !completed, workItem == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.flush(pasteboard: pasteboard, onFinish: onFinish)
            }
        }
        workItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func waitUntilFinished() async {
        guard !completed else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if completed {
                continuation.resume()
            } else {
                continuations.append(continuation)
            }
        }
    }

    func flush(pasteboard: NSPasteboard, onFinish: () -> Void) {
        guard !completed else { return }
        completed = true
        workItem?.cancel()
        workItem = nil
        snapshot.restore(to: pasteboard, ifUnchanged: changeCount)
        onFinish()
        let pending = continuations
        continuations.removeAll(keepingCapacity: false)
        for continuation in pending {
            continuation.resume()
        }
    }
}

private final class PasteKeyCodeCache: @unchecked Sendable {
    static let shared = PasteKeyCodeCache()

    private let state = OSAllocatedUnfairLock<CGKeyCode?>(initialState: nil)
    private let observer: NSObjectProtocol

    private init() {
        let state = self.state
        observer = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: nil
        ) { _ in
            state.withLock { $0 = nil }
        }
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(observer)
    }

    func currentKeyCode(compute: () -> CGKeyCode) -> CGKeyCode {
        if let cached = state.withLock({ $0 }) {
            return cached
        }
        let resolved = compute()
        state.withLock { $0 = resolved }
        return resolved
    }
}

@MainActor final class TextInserter: TextInserting {
    static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    static let autoGeneratedType = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")

    private let pasteboard: NSPasteboard
    private let restoreDelay: TimeInterval
    private let activationTimeout: Duration
    private var pendingRestore: PendingPasteboardRestore?

    init(
        pasteboard: NSPasteboard = .general,
        restoreDelay: TimeInterval = 0.35,
        activationTimeout: Duration = .milliseconds(200)
    ) {
        self.pasteboard = pasteboard
        self.restoreDelay = restoreDelay
        self.activationTimeout = activationTimeout
    }

    func insert(_ text: String, into app: DictationContext, onPaste: () -> Void) async throws {
        guard AXIsProcessTrusted() else { throw UtterError.message("Allow Accessibility access in Settings… to paste text.") }
        guard let target = NSRunningApplication(processIdentifier: app.processID), !target.isTerminated else {
            throw UtterError.message("The original app has closed. Copy the transcript from Utter's menu.")
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processID {
            target.activate()
            try await waitForActivation(processID: app.processID, timeout: activationTimeout)
        }
        try Task.checkCancellation()
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processID else {
            throw UtterError.message("Could not focus \(app.appName). Copy the transcript from Utter's menu.")
        }
        let pasteKey = Self.currentPasteKeyCode()
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: pasteKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: pasteKey, keyDown: false) else {
            throw UtterError.message("Could not send the paste shortcut. Copy the transcript from Utter's menu.")
        }
        // Detach the 350 ms clipboard restore timer so the pipeline returns to .idle immediately after Cmd+V.
        // Rapid re-dictations flush any pending restore before snapshotting, and shutdown() awaits waitForPendingRestore().
        _ = try pasteSchedulingRestore(text) {
            down.flags = .maskCommand; up.flags = .maskCommand
            down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
            onPaste()
        }
    }

    func waitForPendingRestore() async {
        while let pending = pendingRestore {
            await pending.waitUntilFinished()
            if pendingRestore === pending { break }
        }
    }

    /// Kept separate from app activation so non-blocking paste + tracked restoration can be tested directly.
    func pasteAndScheduleRestore(_ text: String, postPaste: () -> Void) throws {
        _ = try pasteSchedulingRestore(text, postPaste: postPaste)
    }

    /// Kept separate from app activation so restoration can be tested without global keystrokes.
    func pasteAndRestore(_ text: String, postPaste: () -> Void) async throws {
        let restore = try pasteSchedulingRestore(text, postPaste: postPaste)
        await restore.waitUntilFinished()
    }

    /// Writes text with transient markers, invokes `postPaste`, and schedules non-blocking clipboard restoration.
    @discardableResult
    private func pasteSchedulingRestore(_ text: String, postPaste: () -> Void) throws -> PendingPasteboardRestore {
        try Task.checkCancellation()
        if let pending = pendingRestore {
            pending.flush(pasteboard: pasteboard) {
                if self.pendingRestore === pending { self.pendingRestore = nil }
            }
        }
        let snapshot = try PasteboardSnapshot(pasteboard: pasteboard)
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string),
              item.setData(Data(), forType: Self.transientType),
              item.setData(Data(), forType: Self.autoGeneratedType),
              pasteboard.writeObjects([item]) else {
            snapshot.restore(to: pasteboard, ifUnchanged: pasteboard.changeCount)
            throw UtterError.message("Could not write the transcript to the clipboard.")
        }
        let changeCount = pasteboard.changeCount
        postPaste()
        // Restoration must finish even when the pipeline is cancelled during this delay.
        let restore = PendingPasteboardRestore(snapshot: snapshot, changeCount: changeCount)
        pendingRestore = restore
        restore.schedule(delay: restoreDelay, pasteboard: pasteboard) {
            if self.pendingRestore === restore { self.pendingRestore = nil }
        }
        return restore
    }

    private func waitForActivation(processID: pid_t, timeout: Duration) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        let center = NSWorkspace.shared.notificationCenter
        let waiter = ActivationWaiter()
        let observer = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.processIdentifier == processID else { return }
            MainActor.assumeIsolated {
                waiter.markActivated()
            }
        }
        defer { center.removeObserver(observer) }

        while NSWorkspace.shared.frontmostApplication?.processIdentifier != processID {
            try Task.checkCancellation()
            let now = clock.now
            guard now < deadline else { return }
            let remaining = now.duration(to: deadline)
            let step = remaining < .milliseconds(15) ? remaining : .milliseconds(15)
            await waiter.wait(for: step) {
                NSWorkspace.shared.frontmostApplication?.processIdentifier == processID
            }
        }
    }

    nonisolated static func currentPasteKeyCode() -> CGKeyCode {
        PasteKeyCodeCache.shared.currentKeyCode {
            computeCurrentPasteKeyCode()
        }
    }

    nonisolated private static func computeCurrentPasteKeyCode() -> CGKeyCode {
        if let current = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
           let data = layoutData(from: current),
           let keyCode = pasteKeyCode(from: data) {
            return keyCode
        }
        if let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
           let data = layoutData(from: ascii),
           let keyCode = pasteKeyCode(from: data) {
            return keyCode
        }
        return CGKeyCode(kVK_ANSI_V)
    }

    nonisolated static func layoutData(from source: TISInputSource) -> Data? {
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let cfData = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue()
        return cfData as Data
    }

    nonisolated static func pasteKeyCode(from layoutData: Data) -> CGKeyCode? {
        // Check Command-modified layer first so layouts like Dvorak-QWERTY-⌘ map Cmd+V to physical V (9),
        // while pure Dvorak/Colemak map Cmd+V to their layout's "v" keycode.
        let commandModifier = UInt32((cmdKey >> 8) & 0xFF)
        let modifierLayers: (UInt32, UInt32) = (commandModifier, 0)
        return layoutData.withUnsafeBytes { rawBuffer -> CGKeyCode? in
            guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            let keyboardType = UInt32(LMGetKbdType())
            var chars: (UniChar, UniChar, UniChar, UniChar) = (0, 0, 0, 0)
            for layerIndex in 0..<2 {
                let modifierState = layerIndex == 0 ? modifierLayers.0 : modifierLayers.1
                for keyCode in UInt16(0)..<UInt16(128) {
                    var deadKeyState: UInt32 = 0
                    var actualLength: Int = 0
                    let status = withUnsafeMutablePointer(to: &chars) { tuplePtr in
                        tuplePtr.withMemoryRebound(to: UniChar.self, capacity: 4) { buf in
                            UCKeyTranslate(
                                base,
                                keyCode,
                                UInt16(kUCKeyActionDown),
                                modifierState,
                                keyboardType,
                                OptionBits(kUCKeyTranslateNoDeadKeysMask),
                                &deadKeyState,
                                4,
                                &actualLength,
                                buf
                            )
                        }
                    }
                    if status == noErr, actualLength == 1 {
                        let ch = chars.0
                        if ch == 0x76 || ch == 0x56 { // 'v' or 'V'
                            return CGKeyCode(keyCode)
                        }
                    }
                }
            }
            return nil
        }
    }
}
