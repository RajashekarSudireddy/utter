import AppKit
import Testing
@testable import Utter

struct HotkeyGestureTests {
    @Test func shortTapDoesNotRecord() {
        var gesture = HotkeyGesture()
        #expect(gesture.handle(.down, at: 0).isEmpty)
        #expect(gesture.handle(.tick, at: 0.149).isEmpty)
        #expect(gesture.handle(.up, at: 0.149).isEmpty)
        #expect(!gesture.isRecording)
    }
    @Test func holdRecordsUntilRelease() {
        var gesture = HotkeyGesture()
        _ = gesture.handle(.down, at: 0)
        #expect(gesture.handle(.tick, at: 0.151) == [.start])
        #expect(gesture.handle(.tick, at: 1).isEmpty)
        #expect(gesture.handle(.up, at: 2) == [.stop])
    }
    @Test func doubleTapLocksAndNextTapStops() {
        var gesture = HotkeyGesture()
        _ = gesture.handle(.down, at: 0)
        _ = gesture.handle(.up, at: 0.05)
        #expect(gesture.handle(.down, at: 0.2) == [.start])
        _ = gesture.handle(.up, at: 0.25)
        #expect(gesture.isLocked)
        #expect(gesture.handle(.tick, at: 2).isEmpty)
        #expect(gesture.handle(.down, at: 3) == [.stop])
        #expect(gesture.handle(.tick, at: 3.2).isEmpty)
        #expect(gesture.handle(.up, at: 3.3).isEmpty)
        #expect(!gesture.isRecording)
    }
    @Test func separatedTapsDoNotLock() {
        var gesture = HotkeyGesture()
        _ = gesture.handle(.down, at: 0)
        _ = gesture.handle(.up, at: 0.05)
        #expect(gesture.handle(.down, at: 0.5).isEmpty)
        #expect(gesture.handle(.up, at: 0.55).isEmpty)
    }
    @Test func escapeResetsAllGestureState() {
        var gesture = HotkeyGesture()
        _ = gesture.handle(.down, at: 0)
        _ = gesture.handle(.tick, at: 0.2)
        #expect(gesture.handle(.escape, at: 0.3) == [.cancel])
        #expect(gesture.handle(.up, at: 0.4).isEmpty)
        #expect(gesture.handle(.down, at: 0.5).isEmpty)
    }
    @Test func chordAbortsArmedAndHeldBeforeLockWithoutAffectingLockedMode() {
        var armed = HotkeyGesture()
        _ = armed.handle(.down, at: 0)
        #expect(armed.handle(.chord, at: 0.05).isEmpty)
        #expect(armed.handle(.tick, at: 0.3).isEmpty)
        #expect(armed.handle(.down, at: 0.15).isEmpty) // lastTap cleared: no double-tap lock!

        var held = HotkeyGesture()
        _ = held.handle(.down, at: 0)
        #expect(held.handle(.tick, at: 0.2) == [.start])
        #expect(held.handle(.chord, at: 0.25) == [.cancel])
        #expect(!held.isRecording)

        var locked = HotkeyGesture()
        _ = locked.handle(.down, at: 0)
        _ = locked.handle(.up, at: 0.05)
        #expect(locked.handle(.down, at: 0.15) == [.start])
        _ = locked.handle(.up, at: 0.2)
        #expect(locked.isLocked)
        #expect(locked.handle(.chord, at: 0.5).isEmpty)
        #expect(locked.isLocked)
    }
}

@MainActor struct HotkeyMonitorTests {
    private func flagsEvent(_ rawFlags: UInt64) throws -> CGEvent {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 61, keyDown: true))
        event.type = .flagsChanged
        event.flags = CGEventFlags(rawValue: rawFlags)
        return event
    }

    private func keyDownEvent(keyCode: CGKeyCode, flags: UInt64 = 0, autorepeat: Int64 = 0) throws -> CGEvent {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true))
        event.flags = CGEventFlags(rawValue: flags)
        event.setIntegerValueField(.keyboardEventAutorepeat, value: autorepeat)
        return event
    }

    @Test func rejectsExtraModifiersAndChordsAcrossAllPresetsAndSchedulesOneShotHoldTimer() throws {
        var clock: TimeInterval = 10
        let monitor = HotkeyMonitor(now: { clock })
        var actions: [HotkeyGesture.Action] = []
        monitor.onAction = { actions.append($0) }

        #expect(!monitor.hasScheduledHoldTimer)

        // 1. Right Option + Left Arrow repeated twice (word navigation) must NEVER start or double-tap lock.
        monitor.preset = .rightOption
        let rightOpt = CGEventFlags.maskAlternate.rawValue | 0x40
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(rightOpt))
        #expect(monitor.hasScheduledHoldTimer)
        clock = 10.03
        monitor.handleEvent(type: .keyDown, event: try keyDownEvent(keyCode: 123, flags: rightOpt))
        #expect(!monitor.hasScheduledHoldTimer)
        clock = 10.08
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(0))
        clock = 10.20
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(rightOpt))
        clock = 10.23
        monitor.handleEvent(type: .keyDown, event: try keyDownEvent(keyCode: 123, flags: rightOpt))
        clock = 10.50
        monitor.firePendingHoldTickForTesting()
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(0))
        #expect(actions.isEmpty)

        // 2. Left Option (0x20) or Right Option + Shift is rejected.
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(CGEventFlags.maskAlternate.rawValue | 0x20))
        #expect(!monitor.hasScheduledHoldTimer)
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(rightOpt | CGEventFlags.maskShift.rawValue | 0x02))
        #expect(!monitor.hasScheduledHoldTimer)
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(0))

        // 3. Right Command + Tab / C rejected.
        monitor.preset = .rightCommand
        let rightCmd = CGEventFlags.maskCommand.rawValue | 0x10
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(rightCmd))
        clock += 0.04
        monitor.handleEvent(type: .keyDown, event: try keyDownEvent(keyCode: 48, flags: rightCmd))
        clock += 0.30
        monitor.firePendingHoldTickForTesting()
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(0))
        #expect(actions.isEmpty)

        // 4. Fn + Arrow rejected; clean Fn hold records and stops, clearing hold timer once started.
        monitor.preset = .fn
        let fnFlag = CGEventFlags.maskSecondaryFn.rawValue
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(fnFlag))
        clock += 0.02
        monitor.handleEvent(type: .keyDown, event: try keyDownEvent(keyCode: 126, flags: fnFlag))
        clock += 0.25
        monitor.firePendingHoldTickForTesting()
        #expect(actions.isEmpty)
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(0))

        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(fnFlag))
        #expect(monitor.hasScheduledHoldTimer)
        clock += 0.20
        monitor.firePendingHoldTickForTesting()
        #expect(!monitor.hasScheduledHoldTimer)
        #expect(actions == [.start])
        clock += 0.50
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(0))
        #expect(actions == [.start, .stop])

        // 5. Control + Option + Command rejected; sequential Control then Option works cleanly.
        actions.removeAll()
        monitor.preset = .controlOption
        let ctrl = CGEventFlags.maskControl.rawValue | 0x01
        let opt = CGEventFlags.maskAlternate.rawValue | 0x20
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(ctrl))
        clock += 0.01
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(ctrl | opt | CGEventFlags.maskCommand.rawValue | 0x08))
        clock += 0.20
        monitor.firePendingHoldTickForTesting()
        #expect(actions.isEmpty)
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(0))

        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(ctrl))
        clock += 0.01
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(ctrl | opt))
        clock += 0.20
        monitor.firePendingHoldTickForTesting()
        #expect(actions == [.start])
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(ctrl))
        #expect(actions == [.start, .stop])
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(0))
    }

    @Test func escapeFiltersIdleAutorepeatAndModifiersAndResetRequiresPhysicalRelease() throws {
        var clock: TimeInterval = 0
        var hasPreCommitWork = false
        let monitor = HotkeyMonitor(now: { clock })
        monitor.canCancel = { hasPreCommitWork }
        var actions: [HotkeyGesture.Action] = []
        monitor.onAction = { actions.append($0) }

        // Esc while idle does NOT fire .cancel.
        monitor.handleEvent(type: .keyDown, event: try keyDownEvent(keyCode: 53))
        #expect(actions.isEmpty)

        // Esc while pre-commit work is active ignores autorepeat and modifier shortcuts (Cmd+Option+Esc, Option+Esc).
        hasPreCommitWork = true
        monitor.handleEvent(type: .keyDown, event: try keyDownEvent(keyCode: 53, autorepeat: 1))
        monitor.handleEvent(type: .keyDown, event: try keyDownEvent(keyCode: 53, flags: CGEventFlags.maskCommand.rawValue | CGEventFlags.maskAlternate.rawValue))
        monitor.handleEvent(type: .keyDown, event: try keyDownEvent(keyCode: 53, flags: CGEventFlags.maskAlternate.rawValue))
        #expect(actions.isEmpty)

        // Plain Esc cancels active pre-commit work.
        monitor.handleEvent(type: .keyDown, event: try keyDownEvent(keyCode: 53))
        #expect(actions == [.cancel])
        actions.removeAll()

        // Hold Right Option -> start recording -> Esc while still holding Right Option cancels AND requires full release!
        let rightOpt = CGEventFlags.maskAlternate.rawValue | 0x40
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(rightOpt))
        clock = 0.20
        monitor.firePendingHoldTickForTesting()
        #expect(actions == [.start])
        monitor.handleEvent(type: .keyDown, event: try keyDownEvent(keyCode: 53, flags: rightOpt))
        #expect(actions == [.start, .cancel])
        actions.removeAll()

        // Touching/releasing Shift while Right Option is STILL held must NOT re-arm recording!
        clock = 0.30
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(rightOpt | CGEventFlags.maskShift.rawValue | 0x02))
        clock = 0.35
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(rightOpt))
        clock = 0.60
        monitor.firePendingHoldTickForTesting()
        #expect(actions.isEmpty)

        // Releasing Right Option completely allows the next press to arm normally.
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(0))
        clock = 0.70
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(rightOpt))
        clock = 0.90
        monitor.firePendingHoldTickForTesting()
        #expect(actions == [.start])
    }

    @Test func modifierEscapeChordNeverStartsHoldOrDoubleTapLockAcrossPresets() throws {
        var clock: TimeInterval = 0
        var hasPreCommitWork = false
        let monitor = HotkeyMonitor(now: { clock })
        monitor.canCancel = { hasPreCommitWork }
        var actions: [HotkeyGesture.Action] = []
        monitor.onAction = { actions.append($0) }

        let cases: [(HotkeyPreset, UInt64)] = [
            (.rightOption, CGEventFlags.maskAlternate.rawValue | 0x40),
            (.rightCommand, CGEventFlags.maskCommand.rawValue | 0x10),
            (.controlOption, CGEventFlags.maskControl.rawValue | 0x01 | CGEventFlags.maskAlternate.rawValue | 0x20),
            (.fn, CGEventFlags.maskSecondaryFn.rawValue)
        ]

        for (preset, flags) in cases {
            monitor.preset = preset
            monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(0))

            // 1. Holding Modifier + Esc >= 150ms must disarm holdTimer and NEVER start recording.
            clock += 1.0
            monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(flags))
            #expect(monitor.hasScheduledHoldTimer)
            clock += 0.03
            monitor.handleEvent(type: .keyDown, event: try keyDownEvent(keyCode: 53, flags: flags))
            #expect(!monitor.hasScheduledHoldTimer)
            clock += 0.30
            monitor.firePendingHoldTickForTesting()
            #expect(actions.isEmpty)
            monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(0))

            // 2. Tapping Modifier + Esc twice quickly (< 150ms each, within 350ms) must NEVER double-tap lock.
            clock += 1.0
            monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(flags))
            clock += 0.03
            monitor.handleEvent(type: .keyDown, event: try keyDownEvent(keyCode: 53, flags: flags))
            clock += 0.03
            monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(0))
            clock += 0.10
            monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(flags))
            clock += 0.03
            monitor.handleEvent(type: .keyDown, event: try keyDownEvent(keyCode: 53, flags: flags))
            clock += 0.03
            monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(0))
            #expect(!monitor.isLocked)
            #expect(actions.isEmpty)

            // 3. Tapping Modifier + Esc first, then tapping clean Modifier within 350ms must NOT lock either.
            clock += 1.0
            monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(flags))
            clock += 0.03
            monitor.handleEvent(type: .keyDown, event: try keyDownEvent(keyCode: 53, flags: flags))
            clock += 0.03
            monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(0))
            clock += 0.10
            monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(flags))
            clock += 0.04
            monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(0))
            #expect(!monitor.isLocked)
            #expect(actions.isEmpty)
        }

        // 4. During active pre-commit processing (canCancel == true, gesture not recording), Option+Esc still must NOT cancel.
        monitor.preset = .rightOption
        hasPreCommitWork = true
        let rightOpt = CGEventFlags.maskAlternate.rawValue | 0x40
        monitor.handleEvent(type: .keyDown, event: try keyDownEvent(keyCode: 53, flags: rightOpt))
        #expect(actions.isEmpty)
    }

    @Test func tapDisabledOnlyCancelsDuringRecordingAndCanStartBlocksProcessingPresses() throws {
        var clock: TimeInterval = 0
        var recordingState = false
        var allowStart = false
        let monitor = HotkeyMonitor(now: { clock })
        monitor.isRecordingState = { recordingState }
        monitor.canStart = { allowStart }
        var actions: [HotkeyGesture.Action] = []
        monitor.onAction = { actions.append($0) }

        let dummyEvent = try keyDownEvent(keyCode: 0)
        // tapDisabledByTimeout while transcribing/cleaning (recordingState == false) must NOT cancel.
        monitor.handleEvent(type: .tapDisabledByTimeout, event: dummyEvent)
        #expect(actions.isEmpty)

        // Pressing hotkey while allowStart == false (.transcribing/.cleaning/.inserting) is ignored.
        let rightOpt = CGEventFlags.maskAlternate.rawValue | 0x40
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(rightOpt))
        clock = 0.25
        monitor.firePendingHoldTickForTesting()
        #expect(actions.isEmpty)
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(0))

        // tapDisabledByTimeout while recording (recordingState == true) cancels.
        recordingState = true
        monitor.handleEvent(type: .tapDisabledByTimeout, event: dummyEvent)
        #expect(actions == [.cancel])

        // Once allowStart becomes true again, pressing hotkey starts cleanly.
        allowStart = true
        monitor.handleEvent(type: .flagsChanged, event: try flagsEvent(rightOpt))
        clock = 0.50
        monitor.firePendingHoldTickForTesting()
        #expect(actions == [.cancel, .start])
    }
}
