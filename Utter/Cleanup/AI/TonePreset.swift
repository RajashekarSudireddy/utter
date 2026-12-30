import Foundation

enum TonePreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case casual, formal, code, neutral
    var id: String { rawValue }
    var title: String { rawValue.capitalized }

    static func resolve(bundleID: String?, overrides: [String: TonePreset] = [:]) -> TonePreset {
        UtterCoreBridge.ensureThread()
        let encodedOverrides = UtterCoreBridge.encodeToneOverrides(overrides)
        let code: UInt8 = UtterCoreBridge.withBytes(encodedOverrides) { ovPtr, ovLen in
            if let bundleID {
                return UtterCoreBridge.withUTF8(bundleID) { idPtr, idLen in
                    utter_cleanup_resolve_tone(true, idPtr, idLen, ovPtr, ovLen)
                }
            }
            return utter_cleanup_resolve_tone(false, nil, 0, ovPtr, ovLen)
        }
        return UtterCoreBridge.tonePreset(from: code)
    }

    var instructions: String {
        let code = UtterCoreBridge.toneCode(self)
        return UtterCoreBridge.callStringOrFallback(fallback: "", initialCapacity: 512) { outPtr, outLen, outHandle, outStatus in
            utter_cleanup_tone_instructions(code, outPtr, outLen, outHandle, outStatus)
        }
    }
}
