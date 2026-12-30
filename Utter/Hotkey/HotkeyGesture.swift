import Foundation

enum HotkeyPreset: String, CaseIterable, Identifiable, Sendable {
    case rightOption, rightCommand, fn, controlOption
    var id: String { rawValue }

    private var presetCode: UInt8 {
        switch self {
        case .rightOption: 0
        case .rightCommand: 1
        case .fn: 2
        case .controlOption: 3
        }
    }

    var title: String {
        let fallback: String
        switch self {
        case .rightOption: fallback = "Right Option"
        case .rightCommand: fallback = "Right Command"
        case .fn: fallback = "Fn"
        case .controlOption: fallback = "Control + Option"
        }
        let code = presetCode
        return UtterCoreBridge.callStringOrFallback(fallback: fallback, initialCapacity: 32) { outPtr, outLen, outHandle, outStatus in
            utter_hotkey_preset_title(code, outPtr, outLen, outHandle, outStatus)
        }
    }
}

/// A clock-driven reducer: a single short tap never starts the microphone.
struct HotkeyGesture: Sendable {
    enum Action: Equatable, Sendable { case start, stop, cancel }
    enum Input: Sendable { case down, up, tick, escape, chord }

    private final class Handle: @unchecked Sendable {
        let raw: UInt64

        init() {
            UtterCoreBridge.ensureThread()
            raw = utter_hotkey_new()
        }

        deinit {
            if raw != 0 {
                UtterCoreBridge.ensureThread()
                _ = utter_hotkey_free(raw)
            }
        }
    }

    private var handle: Handle
    let holdDelay: TimeInterval = 0.15
    let doubleTapDelay: TimeInterval = 0.35

    init() {
        handle = Handle()
    }

    var isRecording: Bool {
        UtterCoreBridge.ensureThread()
        return utter_hotkey_is_recording(handle.raw)
    }

    var isLocked: Bool {
        UtterCoreBridge.ensureThread()
        return utter_hotkey_is_locked(handle.raw)
    }

    func remainingHoldDelay(at time: TimeInterval) -> TimeInterval? {
        UtterCoreBridge.ensureThread()
        var delay: Double = 0
        guard utter_hotkey_remaining_hold_delay(handle.raw, time, &delay) else { return nil }
        return delay
    }

    mutating func reset() {
        if !isKnownUniquelyReferenced(&handle) {
            handle = Handle()
            return
        }
        UtterCoreBridge.ensureThread()
        _ = utter_hotkey_reset(handle.raw)
    }

    mutating func handle(_ input: Input, at time: TimeInterval) -> [Action] {
        let code: UInt8
        switch input {
        case .down: code = 0
        case .up: code = 1
        case .tick: code = 2
        case .escape: code = 3
        case .chord: code = 4
        }
        UtterCoreBridge.ensureThread()
        switch utter_hotkey_handle(handle.raw, code, time) {
        case 1: return [.start]
        case 2: return [.stop]
        case 3: return [.cancel]
        default: return []
        }
    }
}
