import AVFoundation

@MainActor protocol AudioRecording: AnyObject {
    /// Buffers may be retained by the receiver. stop() waits for the final callback.
    var onBuffer: AudioBufferHandler? { get set }
    func start() throws
    func stop() throws -> URL
    func cancel()
}

/// The tap and stop barrier share one queue, so the file is closed before upload.
final class AudioWriter: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.rajashekar.utter.audio")
    let url: URL
    private var file: AVAudioFile?
    private let converter: AVAudioConverter
    private let format: AVAudioFormat
    private var failure: Error?
    var onLevel: ((Float) -> Void)?
    let onBuffer: AudioBufferHandler?

    init(input: AVAudioFormat, url: URL, onBuffer: AudioBufferHandler? = nil) throws {
        self.url = url
        self.onBuffer = onBuffer
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input, to: format) else {
            throw UtterError.message("This microphone's audio format is not supported.")
        }
        self.format = format; self.converter = converter
        file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    func append(_ input: AVAudioPCMBuffer) {
        // Copy because AVAudioEngine owns and reuses its tap buffer after this callback.
        guard let copy = AVAudioPCMBuffer(pcmFormat: input.format, frameCapacity: input.frameLength) else { return }
        copy.frameLength = input.frameLength
        let source = UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList)
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (from, to) in zip(source, destination) {
            if let src = from.mData, let dst = to.mData { memcpy(dst, src, Int(from.mDataByteSize)) }
        }
        queue.async { [self] in
            guard failure == nil, let file else { return }
            let capacity = AVAudioFrameCount(ceil(Double(copy.frameLength) * 16_000 / copy.format.sampleRate)) + 32
            guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
            var supplied = false
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true; status.pointee = .haveData; return copy
            }
            if status == .error { failure = conversionError ?? UtterError.message("Microphone conversion failed."); return }
            do {
                if output.frameLength > 0 {
                    try file.write(from: output)
                    onBuffer?(output)
                    if let samples = output.floatChannelData?[0] {
                        let count = Int(output.frameLength)
                        var sum: Float = 0
                        for i in 0..<count { sum += samples[i] * samples[i] }
                        onLevel?(min(1, sqrt(sum / Float(count)) * 6))
                    }
                }
            } catch { failure = error }
        }
    }
    func finish() throws {
        try queue.sync {
            defer { file = nil }
            if let failure { throw failure }
            // Drain the resampler so the final syllable is not truncated.
            guard let file else { return }
            var status: AVAudioConverterOutputStatus = .haveData
            while status == .haveData {
                guard let tail = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048) else { return }
                var error: NSError?
                status = converter.convert(to: tail, error: &error) { _, inputStatus in
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                if let error { throw error }
                if tail.frameLength > 0 { try file.write(from: tail); onBuffer?(tail) }
            }
        }
    }
}

@MainActor final class AudioRecorder: AudioRecording {
    private let engine = AVAudioEngine()
    private var writer: AudioWriter?
    var onLevel: ((Float) -> Void)?
    var onBuffer: AudioBufferHandler?

    func start() throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw UtterError.message("Allow Microphone access in Permissions before dictating.")
        }
        guard writer == nil else { return }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw UtterError.message("No microphone is available.") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("utter-\(UUID().uuidString).wav")
        let writer: AudioWriter
        do { writer = try AudioWriter(input: format, url: url, onBuffer: onBuffer) }
        catch { try? FileManager.default.removeItem(at: url); throw error }
        writer.onLevel = { [weak self] level in Task { @MainActor in self?.onLevel?(level) } }
        self.writer = writer
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in writer.append(buffer) }
        do { engine.prepare(); try engine.start() }
        catch { cancel(); throw error }
    }
    func stop() throws -> URL {
        guard let writer else { throw UtterError.message("There is no active recording.") }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.writer = nil
        do { try writer.finish(); return writer.url }
        catch { try? FileManager.default.removeItem(at: writer.url); throw error }
    }
    func cancel() {
        guard let writer else { return }
        _ = try? stop()
        try? FileManager.default.removeItem(at: writer.url)
    }
}
