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
}
