import Testing
@testable import Utter

struct TranscriptionReadinessTests {
    @Test func onDeviceShowsAssetsAndOptionalKey() {
        let rows = TranscriptionReadiness.rows(engine: .onDevice, speechReady: false, keyReady: true)
        #expect(rows == [
            .init(title: "Speech assets", ready: false, settings: .transcription),
            .init(title: "OpenRouter key (optional)", ready: true, settings: .key)
        ])
    }

    @Test func cloudRequiresKeyAndIgnoresSpeechAssets() {
        for speechReady in [false, true] {
            for keyReady in [false, true] {
                let rows = TranscriptionReadiness.rows(engine: .openRouter, speechReady: speechReady, keyReady: keyReady)
                #expect(rows == [.init(title: "OpenRouter key (required)", ready: keyReady, settings: .key)])
            }
        }
    }
}
