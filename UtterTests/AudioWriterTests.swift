import AVFoundation
import Testing
@testable import Utter

struct AudioWriterTests {
    @Test func convertsStereo48kToMono16kAACAndClosesFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("utter-conversion-test-\(UUID()).m4a")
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
        #expect(result.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC)
        #expect(result.length >= 159_900)
        #expect(result.length < 162_000)
        let data = try Data(contentsOf: url)
        #expect(data.count > 10_000)
        #expect(data.count < 160_000) // Below half the 320 KB PCM equivalent, including M4A overhead.
    }
}
