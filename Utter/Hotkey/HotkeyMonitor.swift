import AppKit

@MainActor final class HotkeyMonitor {
    var onAction: ((HotkeyGesture.Action) -> Void)?
    var preset: HotkeyPreset = .rightOption { didSet { reset() } }
    private var gesture = HotkeyGesture()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var timer: Timer?
    private var isDown = false
    var isLocked: Bool { gesture.isLocked }

    func start() -> Bool {
        if tap != nil { return true }
        let mask = (CGEventMask(1) << CGEventType.flagsChanged.rawValue) | (CGEventMask(1) << CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.receive(type: type, event: event) }
            return Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                         options: .listenOnly, eventsOfInterest: mask,
                                         callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        timer = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.send(.tick) }
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
        return true
    }
    func stop() {
        timer?.invalidate(); timer = nil
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        source = nil; tap = nil; reset()
    }
    func reset() { gesture = HotkeyGesture(); isDown = false }
    private func send(_ input: HotkeyGesture.Input) {
        for action in gesture.handle(input, at: ProcessInfo.processInfo.systemUptime) { onAction?(action) }
    }
    private func receive(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            onAction?(.cancel); reset()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        if type == .keyDown, event.getIntegerValueField(.keyboardEventKeycode) == 53 {
            reset(); onAction?(.cancel); return
        }
        guard type == .flagsChanged else { return }
        let flags = event.flags
        let down: Bool
        switch preset {
        // Device-dependent NX flags distinguish right modifiers, even if the left is held.
        case .rightOption: down = flags.rawValue & 0x40 != 0
        case .rightCommand: down = flags.rawValue & 0x10 != 0
        case .fn: down = flags.contains(.maskSecondaryFn)
        case .controlOption: down = flags.contains([.maskControl, .maskAlternate])
        }
        guard down != isDown else { return }
        isDown = down
        send(down ? .down : .up)
    }
}
