import Foundation

/// Splits live audio on post-speech pauses while dropping trailing silence and padding short speech chunks.
struct CloudAudioChunker: Sendable {
    static let sampleRate = 16_000
    static let minimumUploadSamples = 2_400 // 0.15 s avoids OpenAI HTTP 400 audio_too_short

    private final class Handle: @unchecked Sendable {
        let raw: UInt64

        init() {
            UtterCoreBridge.ensureThread()
            raw = utter_audio_chunker_new()
        }

        deinit {
            if raw != 0 {
                UtterCoreBridge.ensureThread()
                _ = utter_audio_chunker_free(raw)
            }
        }
    }

    private let handle: Handle

    init() {
        handle = Handle()
    }

    mutating func append<S: Sequence>(_ input: S) -> [Data] where S.Element == Float {
        if let chunks = input.withContiguousStorageIfAvailable({ appendContiguous($0) }) {
            return chunks
        }
        let array = Array(input)
        return array.withUnsafeBufferPointer { appendContiguous($0) }
    }

    private func appendContiguous(_ buffer: UnsafeBufferPointer<Float>) -> [Data] {
        guard !buffer.isEmpty, let base = buffer.baseAddress else { return [] }
        let rawHandle = handle.raw
        let count = buffer.count
        guard let encoded = try? UtterCoreBridge.callBytes(initialCapacity: 64, { outPtr, outLen, outHandle, outStatus in
            utter_audio_chunker_append(rawHandle, base, count, outPtr, outLen, outHandle, outStatus)
        }) else {
            return []
        }
        return UtterCoreBridge.decodeBytesList(encoded)
    }

    mutating func finish() -> Data? {
        let rawHandle = handle.raw
        return try? UtterCoreBridge.callOptionalBytes(initialCapacity: 44 + Self.minimumUploadSamples * 2) { outPtr, outLen, outHandle, outStatus in
            utter_audio_chunker_finish(rawHandle, outPtr, outLen, outHandle, outStatus)
        }
    }
}

enum PCMChunkWAV {
    /// Mono 16 kHz, signed 16-bit little-endian PCM, matching AudioWriter's WAV.
    static func encode(_ samples: [Int16]) -> Data {
        let expectedSize = 44 + samples.count * 2
        let emptySentinel: Int16 = 0
        return samples.withUnsafeBufferPointer { buf in
            withUnsafePointer(to: emptySentinel) { sentinel in
                let ptr = buf.baseAddress ?? sentinel
                return (try? UtterCoreBridge.callBytes(initialCapacity: expectedSize) { outPtr, outLen, outHandle, outStatus in
                    utter_audio_encode_pcm16_wav(
                        ptr,
                        buf.count,
                        UInt32(CloudAudioChunker.sampleRate),
                        outPtr,
                        outLen,
                        outHandle,
                        outStatus
                    )
                }) ?? Data()
            }
        }
    }
}

enum ChunkTranscriptJoiner {
    static func join(_ transcripts: [String]) -> String {
        guard !transcripts.isEmpty else { return "" }
        let encoded = UtterCoreBridge.encodeStringList(transcripts)
        let capacity = max(64, transcripts.reduce(0) { $0 + $1.utf8.count + 1 })
        return UtterCoreBridge.withBytes(encoded) { ptr, len in
            UtterCoreBridge.callStringOrFallback(fallback: "", initialCapacity: capacity) { outPtr, outLen, outHandle, outStatus in
                utter_audio_join_transcripts(ptr, len, outPtr, outLen, outHandle, outStatus)
            }
        }
    }
}
