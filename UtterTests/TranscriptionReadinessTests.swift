import Testing
@testable import Utter

struct TranscriptionReadinessTests {
    private func state(engine: TranscriptionSelection = .onDevice, cleanup: CleanupSelection = .off,
                       microphone: Bool = true, accessibility: Bool = true, inputMonitoring: Bool = true,
                       tapAvailable: Bool = true, speechReady: Bool = true, hasKey: Bool = false) -> Readiness {
        Readiness(engine: engine, cleanup: cleanup, microphone: microphone, accessibility: accessibility,
                  inputMonitoring: inputMonitoring, tapAvailable: tapAvailable, speechReady: speechReady, hasKey: hasKey)
    }

    @Test func engineAndCleanupCombinations() {
        for engine in TranscriptionSelection.allCases {
            for cleanup in CleanupSelection.allCases {
                for hasKey in [false, true] {
                    for speechReady in [false, true] {
                        let value = state(engine: engine, cleanup: cleanup, speechReady: speechReady, hasKey: hasKey)
                        let key = value.rows.first { $0.id == .key }!
                        #expect(key.ready == hasKey)
                        #expect(key.severity == (engine == .openRouter ? .blocker : (cleanup == .openRouter ? .warning : .optional)))
                        #expect(value.rows.contains { $0.id == .speechAssets } == (engine == .onDevice))
                        #expect(value.ready == (engine == .onDevice ? (speechReady || hasKey) : hasKey))
                        if engine == .onDevice, let assets = value.rows.first(where: { $0.id == .speechAssets }) {
                            let fallback = !speechReady && hasKey
                            #expect(assets.severity == (fallback ? .warning : .blocker))
                            #expect(assets.title.contains("audio will be sent to OpenRouter") == fallback)
                        }
                    }
                }
            }
        }
    }
    @Test func permissionsAndHotkeyBlockReadiness() {
        #expect(!state(microphone: false).ready)
        #expect(!state(accessibility: false).ready)
        #expect(!state(inputMonitoring: false).ready)
        let noTap = state(tapAvailable: false)
        #expect(!noTap.ready && noTap.rows.contains { $0.id == .hotkey && !$0.ready })
        #expect(!state(inputMonitoring: false, tapAvailable: false).rows.contains { $0.id == .hotkey })
    }
}
