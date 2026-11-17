import Foundation

enum HotkeyPreset: String, CaseIterable, Identifiable, Sendable {
    case rightOption, rightCommand, fn, controlOption
    var id: String { rawValue }
    var title: String {
        switch self {
        case .rightOption: "Right Option"
        case .rightCommand: "Right Command"
        case .fn: "Fn"
        case .controlOption: "Control + Option"
        }
    }
}

/// A clock-driven reducer: a single short tap never starts the microphone.
struct HotkeyGesture: Sendable {
    enum Action: Equatable, Sendable { case start, stop, cancel }
    enum Input: Sendable { case down, up, tick, escape, chord }
    private(set) var isRecording = false
    private(set) var isLocked = false
    private var pressedAt: TimeInterval?
    private var lastTap: TimeInterval?
    private var consumedPress = false
    let holdDelay: TimeInterval = 0.15
    let doubleTapDelay: TimeInterval = 0.35

    func remainingHoldDelay(at time: TimeInterval) -> TimeInterval? {
        guard let pressedAt, !consumedPress, !isRecording else { return nil }
        return holdDelay - (time - pressedAt)
    }

    mutating func handle(_ input: Input, at time: TimeInterval) -> [Action] {
        switch input {
        case .escape:
            let active = isRecording
            self = HotkeyGesture()
            return active ? [.cancel] : []
        case .chord:
            guard !isLocked else { return [] }
            if isRecording {
                self = HotkeyGesture()
                return [.cancel]
            }
            pressedAt = nil
            lastTap = nil
            consumedPress = false
            return []
        case .down:
            guard pressedAt == nil else { return [] }
            pressedAt = time
            consumedPress = false
            if isLocked {
                isRecording = false
                isLocked = false
                consumedPress = true
                lastTap = nil
                return [.stop]
            }
            if let lastTap, time - lastTap <= doubleTapDelay {
                isLocked = true
                isRecording = true
                self.lastTap = nil
                return [.start]
            }
        case .tick:
            if let pressedAt, !consumedPress, !isRecording, time - pressedAt >= holdDelay {
                isRecording = true
                lastTap = nil
                return [.start]
            }
        case .up:
            guard let pressedAt else { return [] }
            self.pressedAt = nil
            if consumedPress { consumedPress = false; return [] }
            if isLocked { return [] }
            if isRecording {
                isRecording = false
                return [.stop]
            }
            // A stalled timer must not turn a real hold into a double-tap candidate.
            lastTap = time - pressedAt < holdDelay ? time : nil
        }
        return []
    }
}
