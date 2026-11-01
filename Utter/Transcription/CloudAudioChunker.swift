import Foundation

/// Boundaries only: retain all audio, including pauses and quiet speech.
struct CloudAudioChunker {
    static let sampleRate = 16_000
    private let windowSamples = 160 // 10 ms
    private let pauseSamples = 5600 // 350 ms
    private let minimumSamples = 32_000
    private let maximumSamples = 240_000
    private let silenceThreshold: Float = 0.01 // -40 dBFS RMS
    private var samples: [Int16] = []
    private var energy: Float = 0
    private var windowCount = 0
    private var quietSamples = 0
    private var heardSpeech = false

    mutating func append<S: Sequence>(_ input: S) -> [Data] where S.Element == Float {
        var chunks: [Data] = []
        for sample in input {
            let value = sample.isFinite ? max(-1, min(1, sample)) : 0
            samples.append(Int16((value * 32767).rounded()).littleEndian)
            energy += value * value
            windowCount += 1
            guard windowCount == windowSamples else { continue }
            if sqrt(energy / Float(windowSamples)) >= silenceThreshold {
                heardSpeech = true; quietSamples = 0
            } else { quietSamples += windowSamples }
            energy = 0; windowCount = 0
            if samples.count >= maximumSamples
                || (heardSpeech && samples.count >= minimumSamples && quietSamples >= pauseSamples) {
                chunks.append(takeChunk())
            }
        }
        return chunks
    }

    mutating func finish() -> Data? { samples.isEmpty ? nil : takeChunk() }

    private mutating func takeChunk() -> Data {
        let result = PCMChunkWAV.encode(samples)
        samples.removeAll(keepingCapacity: true)
        energy = 0; windowCount = 0; quietSamples = 0; heardSpeech = false
        return result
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
        return words.joined(separator: " ")
    }
}
