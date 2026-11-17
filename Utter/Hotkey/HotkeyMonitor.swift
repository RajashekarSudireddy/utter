import AppKit

extension HotkeyPreset {
    private static let leftControlMask: UInt64 = 0x0001
    private static let anyShiftDeviceMask: UInt64 = 0x0006
    private static let leftCommandMask: UInt64 = 0x0008
    private static let rightCommandMask: UInt64 = 0x0010
    private static let leftOptionMask: UInt64 = 0x0020
    private static let rightOptionMask: UInt64 = 0x0040
    private static let rightControlMask: UInt64 = 0x2000

    func anyModifierHeld(_ flags: CGEventFlags) -> Bool {
        switch self {
        case .rightOption:
            return (flags.rawValue & Self.rightOptionMask) != 0
        case .rightCommand:
            return (flags.rawValue & Self.rightCommandMask) != 0
        case .fn:
            return flags.contains(.maskSecondaryFn)
        case .controlOption:
            return flags.contains(.maskControl)
                || flags.contains(.maskAlternate)
                || (flags.rawValue & (Self.leftControlMask | Self.rightControlMask | Self.leftOptionMask | Self.rightOptionMask)) != 0
        }
    }

    func hasDisallowedModifiers(_ flags: CGEventFlags) -> Bool {
        let raw = flags.rawValue
        let hasShift = flags.contains(.maskShift) || (raw & Self.anyShiftDeviceMask) != 0
        let hasControl = flags.contains(.maskControl) || (raw & (Self.leftControlMask | Self.rightControlMask)) != 0
        let hasOption = flags.contains(.maskAlternate) || (raw & (Self.leftOptionMask | Self.rightOptionMask)) != 0
        let hasCommand = flags.contains(.maskCommand) || (raw & (Self.leftCommandMask | Self.rightCommandMask)) != 0
        let hasFn = flags.contains(.maskSecondaryFn)

        switch self {
        case .rightOption:
            let rightOpt = (raw & Self.rightOptionMask) != 0
            let leftOpt = (raw & Self.leftOptionMask) != 0 || (flags.contains(.maskAlternate) && !rightOpt)
            return leftOpt || hasShift || hasControl || hasCommand || hasFn
        case .rightCommand:
            let rightCmd = (raw & Self.rightCommandMask) != 0
            let leftCmd = (raw & Self.leftCommandMask) != 0 || (flags.contains(.maskCommand) && !rightCmd)
            return leftCmd || hasShift || hasControl || hasOption || hasFn
        case .fn:
            return hasShift || hasControl || hasOption || hasCommand
        case .controlOption:
            return hasShift || hasCommand || hasFn
        }
    }

    func matchesExactly(_ flags: CGEventFlags) -> Bool {
        guard !hasDisallowedModifiers(flags) else { return false }
        switch self {
        case .rightOption:
            return (flags.rawValue & Self.rightOptionMask) != 0
        case .rightCommand:
            return (flags.rawValue & Self.rightCommandMask) != 0
        case .fn:
            return flags.contains(.maskSecondaryFn)
        case .controlOption:
            let hasCtrl = flags.contains(.maskControl) || (flags.rawValue & (Self.leftControlMask | Self.rightControlMask)) != 0
            let hasOpt = flags.contains(.maskAlternate) || (flags.rawValue & (Self.leftOptionMask | Self.rightOptionMask)) != 0
            return hasCtrl && hasOpt
        }
    }
}

@MainActor final class HotkeyMonitor {
    private static let escapeKeyCode: Int64 = 53
    private static let escapeDisallowedModifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl]

    var onAction: ((HotkeyGesture.Action) -> Void)?
    var canStart: (() -> Bool)?
    var canCancel: (() -> Bool)?
    var isRecordingState: (() -> Bool)?
    var preset: HotkeyPreset = .rightOption { didSet { reset() } }

    private let now: () -> TimeInterval
    private var gesture = HotkeyGesture()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var holdTimer: Timer?
    private var isDown = false
    private var awaitingRelease = false
    private var lastFlags: CGEventFlags = []

    var isLocked: Bool { gesture.isLocked }
    var hasScheduledHoldTimer: Bool { holdTimer?.isValid == true }

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    func start() -> Bool {
        if tap != nil { return true }
        let mask = (CGEventMask(1) << CGEventType.flagsChanged.rawValue) | (CGEventMask(1) << CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.handleEvent(type: type, event: event) }
            return Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                         options: .listenOnly, eventsOfInterest: mask,
                                         callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        lastFlags = CGEventSource.flagsState(.combinedSessionState)
        awaitingRelease = preset.anyModifierHeld(lastFlags)
        return true
    }

    func stop() {
        cancelHoldTimer()
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        source = nil; tap = nil
        lastFlags = []
        awaitingRelease = false
        gesture = HotkeyGesture()
        isDown = false
    }

    func reset() {
        cancelHoldTimer()
        if isDown || preset.anyModifierHeld(lastFlags) {
            awaitingRelease = true
        }
        gesture = HotkeyGesture()
        isDown = false
    }

    func firePendingHoldTickForTesting() {
        send(.tick)
    }

    func handleEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let shouldCancel = isRecordingState?() ?? gesture.isRecording
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
                lastFlags = CGEventSource.flagsState(.combinedSessionState)
            }
            reset()
            if tap != nil {
                awaitingRelease = preset.anyModifierHeld(lastFlags)
            }
            if shouldCancel { onAction?(.cancel) }
            return
        }

        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if keyCode == Self.escapeKeyCode {
                handleEscape(event: event)
            } else {
                handleNonEscapeKeyDown(event: event)
            }
            return
        }

        guard type == .flagsChanged else { return }
        let flags = event.flags
        lastFlags = flags

        if !preset.anyModifierHeld(flags) {
            awaitingRelease = false
        }

        if preset.hasDisallowedModifiers(flags) {
            if preset.anyModifierHeld(flags) {
                awaitingRelease = true
            }
            if isDown {
                isDown = false
            }
            if !gesture.isLocked {
                send(.chord)
            }
            return
        }

        if awaitingRelease {
            return
        }

        let down = preset.matchesExactly(flags)
        guard down != isDown else { return }
        if down, let canStart, !canStart() {
            awaitingRelease = true
            return
        }
        isDown = down
        send(down ? .down : .up)
    }

    private func handleEscape(event: CGEvent) {
        guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return }
        let flags = event.flags
        let holdingOnlyActiveHotkey = isDown && gesture.isRecording && !gesture.isLocked && preset.matchesExactly(flags)
        guard holdingOnlyActiveHotkey || flags.intersection(Self.escapeDisallowedModifiers).isEmpty else { return }

        let gestureWasRecording = gesture.isRecording
        let hasPreCommitWork = gestureWasRecording || (canCancel?() ?? false)
        guard hasPreCommitWork else {
            if gesture.remainingHoldDelay(at: now()) != nil {
                if isDown || preset.anyModifierHeld(lastFlags) { awaitingRelease = true }
                isDown = false
                _ = gesture.handle(.escape, at: now())
                cancelHoldTimer()
            }
            return
        }

        if isDown || preset.anyModifierHeld(lastFlags) {
            awaitingRelease = true
        }
        isDown = false
        send(.escape)
        if !gestureWasRecording {
            onAction?(.cancel)
        }
    }

    private func handleNonEscapeKeyDown(event: CGEvent) {
        guard !gesture.isLocked else { return }
        if isDown || preset.anyModifierHeld(lastFlags) || preset.anyModifierHeld(event.flags) {
            awaitingRelease = true
            isDown = false
        }
        send(.chord)
    }

    private func send(_ input: HotkeyGesture.Input) {
        let timestamp = now()
        let actions = gesture.handle(input, at: timestamp)
        updateHoldTimer(at: timestamp)
        for action in actions { onAction?(action) }
    }

    private func updateHoldTimer(at timestamp: TimeInterval) {
        guard let remaining = gesture.remainingHoldDelay(at: timestamp) else {
            cancelHoldTimer()
            return
        }
        if remaining <= 0 {
            cancelHoldTimer()
            send(.tick)
            return
        }
        guard holdTimer == nil else { return }
        let timer = Timer(timeInterval: max(0.001, remaining), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.holdTimer = nil
                self.send(.tick)
            }
        }
        holdTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func cancelHoldTimer() {
        holdTimer?.invalidate()
        holdTimer = nil
    }
}
