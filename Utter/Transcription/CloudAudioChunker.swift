import Accelerate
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
    private var scratchFloats: [Float] = []
    private var scratchInt16: [Int16] = []
    private var energy: Float = 0
    private var windowCount = 0
    private var quietSamples = 0
    private var heardSpeech = false
    private var noiseFloor: Float = 0.005
    private var speechLevel: Float = 0

    init() {
        samples.reserveCapacity(minimumSamples + pauseSamples)
        scratchFloats = [Float](repeating: 0, count: windowSamples)
        scratchInt16 = [Int16](repeating: 0, count: windowSamples)
    }

    private var pauseThreshold: Float {
        max(baseSilenceThreshold, min(ambientCeiling, max(noiseFloor * 1.8, speechLevel * 0.25)))
    }

    mutating func append<S: Sequence>(_ input: S) -> [Data] where S.Element == Float {
        var chunks: [Data] = []
        let handled = input.withContiguousStorageIfAvailable { buffer -> Bool in
            appendContiguous(buffer, chunks: &chunks)
            return true
        }
        if handled == true {
            return chunks
        }
        for sample in input {
            appendScalar(sample, chunks: &chunks)
        }
        return chunks
    }

    private mutating func appendContiguous(_ buffer: UnsafeBufferPointer<Float>, chunks: inout [Data]) {
        guard let base = buffer.baseAddress, !buffer.isEmpty else { return }
        let total = buffer.count
        var offset = 0

        // Complete any partial 10 ms window before entering the SIMD full-window loop.
        if windowCount > 0 {
            let needed = min(windowSamples - windowCount, total)
            for i in 0..<needed {
                appendScalar(base[i], chunks: &chunks)
            }
            offset = needed
        }

        var low: Float = -1.0
        var high: Float = 1.0
        var scale: Float = 32767.0
        let winLen = vDSP_Length(windowSamples)

        while offset + windowSamples <= total {
            let ptr = base.advanced(by: offset)
            var rms: Float = 0
            vDSP_vclip(ptr, 1, &low, &high, &scratchFloats, 1, winLen)
            vDSP_rmsqv(scratchFloats, 1, &rms, winLen)
            if !rms.isFinite {
                for i in 0..<windowSamples {
                    appendScalar(ptr[i], chunks: &chunks)
                }
                offset += windowSamples
                continue
            }
            vDSP_vsmul(scratchFloats, 1, &scale, &scratchFloats, 1, winLen)
            vDSP_vfixr16(scratchFloats, 1, &scratchInt16, 1, winLen)
            #if _endian(big)
            for i in 0..<windowSamples { scratchInt16[i] = scratchInt16[i].littleEndian }
            #endif
            samples.append(contentsOf: scratchInt16)
            processWindow(rms: rms, chunks: &chunks)
            offset += windowSamples
        }

        while offset < total {
            appendScalar(base[offset], chunks: &chunks)
            offset += 1
        }
    }

    @inline(__always)
    private mutating func appendScalar(_ sample: Float, chunks: inout [Data]) {
        let value = sample.isFinite ? max(-1, min(1, sample)) : 0
        samples.append(Int16((value * 32767).rounded()).littleEndian)
        energy += value * value
        windowCount += 1
        guard windowCount == windowSamples else { return }
        let rms = sqrt(energy / Float(windowSamples))
        energy = 0
        windowCount = 0
        processWindow(rms: rms, chunks: &chunks)
    }

    @inline(__always)
    private mutating func processWindow(rms: Float, chunks: inout [Data]) {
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
        if samples.count >= maximumSamples
            || (heardSpeech && samples.count >= minimumSamples && quietSamples >= pauseSamples) {
            chunks.append(takeChunk())
        }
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
        let pcmByteCount = samples.count * 2
        var data = Data(capacity: 44 + pcmByteCount)
        func append<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        append(UInt32(36 + pcmByteCount))
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(CloudAudioChunker.sampleRate)); append(UInt32(CloudAudioChunker.sampleRate * 2))
        append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(UInt32(pcmByteCount))
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}

enum ChunkTranscriptJoiner {
    private static let punctuation = CharacterSet.punctuationCharacters.union(.symbols)

    private static func normalizedKey(_ word: String) -> String {
        word.trimmingCharacters(in: punctuation).lowercased()
    }

    static func join(_ transcripts: [String]) -> String {
        var words: [String] = []
        var tailKeys: [String] = []
        for text in transcripts {
            let next = text.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !next.isEmpty else { continue }
            let maxOverlap = min(8, words.count, next.count)
            var overlap = 0
            if maxOverlap > 0 {
                let prefixKeys = next.prefix(maxOverlap).map(normalizedKey)
                var candidate = maxOverlap
                while candidate > 0 {
                    let tailStart = tailKeys.count - candidate
                    var matches = true
                    for i in 0..<candidate {
                        let k = tailKeys[tailStart + i]
                        if k.isEmpty || k != prefixKeys[i] {
                            matches = false
                            break
                        }
                    }
                    if matches {
                        overlap = candidate
                        break
                    }
                    candidate -= 1
                }
            }
            let appended = next.dropFirst(overlap)
            words.append(contentsOf: appended)
            tailKeys.append(contentsOf: appended.map(normalizedKey))
            if tailKeys.count > 8 {
                tailKeys.removeFirst(tailKeys.count - 8)
            }
        }
        guard let first = words.first else { return "" }
        var joined = ""
        joined.reserveCapacity(words.reduce(0) { $0 + $1.utf8.count + 1 })
        joined.append(first)
        for word in words.dropFirst() {
            if let left = joined.unicodeScalars.last, let right = word.unicodeScalars.first,
               isSpaceFreeScript(left) && isSpaceFreeScript(right) {
                joined.append(word)
            } else {
                joined.append(" ")
                joined.append(word)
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
