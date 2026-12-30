import Foundation
import Testing
@testable import Utter

@MainActor
struct RecordingOverlayTests {
    @Test func waveformEngineStaysBoundedAndPeaksAtCenterDuringSpeech() {
        let engine = WaveformEngine()
        var time: TimeInterval = 10.0

        // Drive loud speech for several frames so attack + radial trail fill smoothly.
        for _ in 0..<15 {
            engine.step(targetLevel: 0.9, at: time)
            time += 1.0 / 60.0
        }

        #expect(engine.bars.count == WaveformEngine.barCount)
        #expect(engine.bars.allSatisfy { $0 >= 0.09 && $0 <= 1.0 })
        #expect(engine.bars[WaveformEngine.centerIndex] > engine.bars[0])
        #expect(engine.bars[WaveformEngine.centerIndex] > engine.bars[WaveformEngine.barCount - 1])
        #expect(engine.smoothedLevel > 0.6)

        // Silence decays smoothly back down toward ambient idle levels.
        for _ in 0..<45 {
            engine.step(targetLevel: 0.0, at: time)
            time += 1.0 / 60.0
        }
        #expect(engine.smoothedLevel < 0.05)
        #expect(engine.bars.allSatisfy { $0 >= 0.09 && $0 <= 0.25 })
    }

    @Test func waveformEngineHandlesNonFiniteAndReduceMotionSafely() {
        let engine = WaveformEngine()
        engine.step(targetLevel: .nan, at: 1.0)
        #expect(engine.smoothedLevel == 0)
        #expect(engine.bars.allSatisfy { $0.isFinite && $0 >= 0.09 && $0 <= 1.0 })

        engine.step(targetLevel: .infinity, at: 1.016)
        #expect(engine.smoothedLevel == 0)

        engine.step(targetLevel: 0.75, at: 2.0, reduceMotion: true)
        #expect(engine.bars[WaveformEngine.centerIndex] > 0.8)
        #expect(engine.bars[WaveformEngine.centerIndex] > engine.bars[0])
    }

    @Test func processingWaveStaysWithinNormalizedBounds() {
        for step in 0..<30 {
            let time = Double(step) * 0.05
            for i in 0..<9 {
                let h = WaveformEngine.processingBarHeight(index: i, count: 9, time: time, speed: 0.68)
                #expect(h >= 0.14 && h <= 1.0)
            }
        }
    }
}
