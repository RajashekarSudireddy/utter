import Foundation

/// Splits live audio on post-speech pauses while dropping trailing silence and padding short speech chunks.
struct CloudAudioChunker {
    static let sampleRate = 16_000
    static let minimumUploadSamples = 2_400 // 0.15 s avoids OpenAI HTTP 400 audio_too_short
    private let windowSamples = 160 // 10 ms
    private let pauseSamples = 5600 // 350 ms
    private let minimumSamples = 32_000
    private let maximumSamples = 240_000
    private let baseSilenceThreshold: Float = 0.012 // -38.4 dBFS RMS
    private let ambientCeiling: Float = 0.045 // -27 dBFS RMS ceiling for room noise adaptation
    private var samples: [Int16] = []
    private var energy: Float = 0
    private var windowCount = 0
    private var quietSamples = 0
    private var heardSpeech = false
    private var noiseFloor: Float = 0.005
    private var speechLevel: Float = 0

    private var pauseThreshold: Float {
        max(baseSilenceThreshold, min(ambientCeiling, max(noiseFloor * 1.8, speechLevel * 0.25)))
    }

    mutating func append<S: Sequence>(_ input: S) -> [Data] where S.Element == Float {
        var chunks: [Data] = []
        for sample in input {
            let value = sample.isFinite ? max(-1, min(1, sample)) : 0
            samples.append(Int16((value * 32767).rounded()).littleEndian)
            energy += value * value
            windowCount += 1
            guard windowCount == windowSamples else { continue }
            let rms = sqrt(energy / Float(windowSamples))
            if rms >= pauseThreshold {
                heardSpeech = true
                quietSamples = 0
                speechLevel = speechLevel == 0 ? rms : max(rms, speechLevel * 0.995)
            } else {
                quietSamples += windowSamples
                if rms < noiseFloor {
                    noiseFloor = 0.8 * noiseFloor + 0.2 * rms
                } else if rms <= ambientCeiling {
                    noiseFloor = 0.95 * noiseFloor + 0.05 * rms
                }
            }
            energy = 0; windowCount = 0
            if samples.count >= maximumSamples
                || (heardSpeech && samples.count >= minimumSamples && quietSamples >= pauseSamples) {
                chunks.append(takeChunk())
            }
        }
        return chunks
    }

    mutating func finish() -> Data? {
        guard !samples.isEmpty else { return nil }
        if windowCount > 0 {
            let rms = sqrt(energy / Float(windowCount))
            if rms >= pauseThreshold {
                heardSpeech = true
            }
        }
        guard heardSpeech else {
            resetChunk()
            return nil
        }
        if samples.count < Self.minimumUploadSamples {
            samples.append(contentsOf: repeatElement(Int16(0), count: Self.minimumUploadSamples - samples.count))
        }
        return takeChunk()
    }

    private mutating func takeChunk() -> Data {
        let result = PCMChunkWAV.encode(samples)
        resetChunk()
        return result
    }

    private mutating func resetChunk() {
        samples.removeAll(keepingCapacity: true)
        energy = 0; windowCount = 0; quietSamples = 0; heardSpeech = false
    }
}

enum PCMChunkWAV {
    /// Mono 16 kHz, signed 16-bit little-endian PCM, matching AudioWriter's WAV.
    static func encode(_ samples: [Int16]) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        append(UInt32(36 + samples.count * 2))
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(CloudAudioChunker.sampleRate)); append(UInt32(CloudAudioChunker.sampleRate * 2))
        append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(UInt32(samples.count * 2))
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}

enum ChunkTranscriptJoiner {
    static func join(_ transcripts: [String]) -> String {
        var words: [String] = []
        let punctuation = CharacterSet.punctuationCharacters.union(.symbols)
        func key(_ word: String) -> String { word.trimmingCharacters(in: punctuation).lowercased() }
        for text in transcripts {
            let next = text.split(whereSeparator: \.isWhitespace).map(String.init)
            var overlap = min(8, words.count, next.count)
            while overlap > 0 {
                let suffix = words.suffix(overlap).map(key), prefix = next.prefix(overlap).map(key)
                if suffix == prefix && suffix.allSatisfy({ !$0.isEmpty }) { break }
                overlap -= 1
            }
            words.append(contentsOf: next.dropFirst(overlap))
        }
        guard var joined = words.first else { return "" }
        for word in words.dropFirst() {
            if let left = joined.unicodeScalars.last, let right = word.unicodeScalars.first,
               isSpaceFreeScript(left) && isSpaceFreeScript(right) {
                joined += word
            } else {
                joined += " " + word
            }
        }
        return joined
    }

    private static func isSpaceFreeScript(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x0E00...0x0E7F,   // Thai
             0x3000...0x303F,   // CJK Symbols and Punctuation
             0x3040...0x309F,   // Hiragana
             0x30A0...0x30FF,   // Katakana
             0x3100...0x312F,   // Bopomofo
             0x31A0...0x31BF,   // Bopomofo Extended
             0x31F0...0x31FF,   // Katakana Phonetic Extensions
             0x3400...0x4DBF,   // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF,   // CJK Unified Ideographs
             0xF900...0xFAFF,   // CJK Compatibility Ideographs
             0xFF01...0xFF60,   // Fullwidth ASCII / CJK punctuation
             0x20000...0x2FA1F: // CJK Unified Ideographs Extensions B–F & Supplement
            return true
        default:
            return false
        }
    }
}
