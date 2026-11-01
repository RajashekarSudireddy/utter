import AVFoundation
import Testing
@testable import Utter

struct AudioWriterTests {
    @Test func convertsStereo48kToMono16kWAVAndClosesFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("utter-conversion-test-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        buffer.frameLength = 4800
        let channels = try #require(buffer.floatChannelData)
        for channel in 0..<2 {
            for frame in 0..<4800 { channels[channel][frame] = 0.25 * sin(Float(frame) * 2 * .pi * 440 / 48_000) }
        }
        let writer = try AudioWriter(input: format, url: url)
        for _ in 0..<100 { writer.append(buffer) }
        try writer.finish()
        let result = try AVAudioFile(forReading: url)
        #expect(result.fileFormat.sampleRate == 16_000)
        #expect(result.fileFormat.channelCount == 1)
        let description = result.fileFormat.streamDescription.pointee
        #expect(description.mFormatID == kAudioFormatLinearPCM)
        #expect(description.mBitsPerChannel == 16)
        #expect(description.mBytesPerFrame == 2)
        #expect(description.mFormatFlags & kAudioFormatFlagIsFloat == 0)
        #expect(description.mFormatFlags & kAudioFormatFlagIsBigEndian == 0)
        #expect(description.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0)
        #expect(result.length >= 159_900)
        #expect(result.length < 162_000)
        let data = try Data(contentsOf: url)
        #expect(String(decoding: data.prefix(4), as: UTF8.self) == "RIFF")
        #expect(String(decoding: data[8..<12], as: UTF8.self) == "WAVE")
        #expect(data.count >= result.length * 2)
        #expect(data.count <= result.length * 2 + 4096) // Allow AVAudioFile's 4 KB WAV header.
        let request = try OpenRouterRequestBuilder.transcription(audio: data, format: writer.url.pathExtension,
                                                               model: "microsoft/mai-transcribe-2", key: "test", hints: nil)
        let requestData = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: requestData) as? [String: Any])
        #expect((body["input_audio"] as? [String: String])?["format"] == "wav")
    }
}
