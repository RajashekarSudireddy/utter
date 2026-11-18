import AVFoundation
import Testing
@testable import Utter

@MainActor private final class FakeAudioEngine: AudioEngineControlling {
    let token = NSObject()
    var notificationObject: AnyObject { token }
    var inputFmt: AVAudioFormat
    var outputFmt: AVAudioFormat
    var tapBlock: (@Sendable (AVAudioPCMBuffer) -> Void)?
    var startError: Error?
    var started = false
    var tornDown = false

    init(sampleRate: Double = 48_000, channels: AVAudioChannelCount = 1) {
        if sampleRate > 0, channels > 0,
           let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: channels, interleaved: false) {
            inputFmt = fmt
            outputFmt = fmt
        } else {
            var streamDesc = AudioStreamBasicDescription(
                mSampleRate: sampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 0,
                mFramesPerPacket: 1,
                mBytesPerFrame: 0,
                mChannelsPerFrame: channels,
                mBitsPerChannel: 32,
                mReserved: 0
            )
            let zeroFmt = AVAudioFormat(streamDescription: &streamDesc)
                ?? AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
            inputFmt = zeroFmt
            outputFmt = zeroFmt
        }
    }

    func inputFormat() -> AVAudioFormat { inputFmt }
    func outputFormat() -> AVAudioFormat { outputFmt }
    func installTap(bufferSize: AVAudioFrameCount, block: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
        tapBlock = block
    }
    func prepareAndStart() throws {
        if let startError { throw startError }
        started = true
    }
    func teardown() {
        tornDown = true
        tapBlock = nil
    }
}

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

    @Test func handlesFractional44100AndMidStreamBluetoothFormatSwitchAndClampedMemcpy() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("utter-hotswap-writer-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format44k = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false))
        let format24k = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false))
        let buf44 = try #require(AVAudioPCMBuffer(pcmFormat: format44k, frameCapacity: 4410))
        buf44.frameLength = 4410
        // Inflate source mDataByteSize beyond destination capacity to verify memcpy clamping safety.
        buf44.mutableAudioBufferList.pointee.mBuffers.mDataByteSize = 4410 * 16
        let buf24 = try #require(AVAudioPCMBuffer(pcmFormat: format24k, frameCapacity: 2400))
        buf24.frameLength = 2400

        let writer = try AudioWriter(input: format44k, url: url)
        writer.append(buf44)
        writer.append(buf24)
        try writer.finish()
        let result = try AVAudioFile(forReading: url)
        #expect(result.length >= 3_100)
        #expect(result.fileFormat.sampleRate == 16_000)
    }

    @Test @MainActor func recorderCreatesFreshEngineValidatesFormatAndHandlesHotSwapAndDisconnect() throws {
        let deniedRecorder = AudioRecorder(makeEngine: { FakeAudioEngine() }, authorizationStatus: { .denied })
        #expect(throws: (any Error).self) {
            try deniedRecorder.start()
        }
        do {
            try deniedRecorder.start()
        } catch {
            #expect(error.localizedDescription == "Allow Microphone access in Settings… before dictating.")
        }

        // Invalid 0-channel format fails before tap installation.
        let zeroChannelEngine = FakeAudioEngine(sampleRate: 48_000, channels: 0)
        let badFormatRecorder = AudioRecorder(makeEngine: { zeroChannelEngine }, authorizationStatus: { .authorized })
        do {
            try badFormatRecorder.start()
            Issue.record("Expected invalid format failure")
        } catch {
            #expect(error.localizedDescription == "No microphone is available.")
            #expect(zeroChannelEngine.tapBlock == nil)
        }

        // Fresh engine per recording + seamless hot-swap on AVAudioEngineConfigurationChange + interruption on disconnect.
        let engine1 = FakeAudioEngine(sampleRate: 48_000, channels: 1)
        let engine2 = FakeAudioEngine(sampleRate: 24_000, channels: 1)
        let disconnectedEngine = FakeAudioEngine(sampleRate: 48_000, channels: 0)
        var queue: [FakeAudioEngine] = [engine1, engine2, disconnectedEngine]
        let recorder = AudioRecorder(
            makeEngine: { queue.removeFirst() },
            authorizationStatus: { .authorized }
        )
        var interrupted = false
        recorder.onInterruption = { interrupted = true }

        try recorder.start()
        #expect(engine1.started)
        let buf1 = try #require(AVAudioPCMBuffer(pcmFormat: engine1.outputFmt, frameCapacity: 4800))
        buf1.frameLength = 4800
        engine1.tapBlock?(buf1)

        // Simulate AirPods HFP configuration change -> swaps to engine2 seamlessly.
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine1.notificationObject)
        #expect(engine1.tornDown)
        #expect(engine2.started)
        #expect(!interrupted)

        let buf2 = try #require(AVAudioPCMBuffer(pcmFormat: engine2.outputFmt, frameCapacity: 2400))
        buf2.frameLength = 2400
        engine2.tapBlock?(buf2)

        // Simulate unplugging the last microphone -> triggers onInterruption instead of freezing.
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine2.notificationObject)
        #expect(engine2.tornDown)
        #expect(interrupted)

        let wavURL = try recorder.stop()
        defer { try? FileManager.default.removeItem(at: wavURL) }
        let file = try AVAudioFile(forReading: wavURL)
        #expect(file.length > 0)
    }
}
