import AVFoundation

@MainActor protocol AudioRecording: AnyObject {
    /// Buffers may be retained by the receiver. stop() waits for the final callback.
    var onBuffer: AudioBufferHandler? { get set }
    var onInterruption: (() -> Void)? { get set }
    func start() throws
    func stop() throws -> URL
    func cancel()
}

extension AudioRecording {
    var onInterruption: (() -> Void)? {
        get { nil }
        set {}
    }
}

private struct SendablePCMBuffer: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
}

/// The tap and stop barrier share one queue, so the file is closed before upload.
final class AudioWriter: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.rajashekar.utter.audio")
    let url: URL
    private var file: AVAudioFile?
    private var converter: AVAudioConverter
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
        guard input.frameLength > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: input.format, frameCapacity: input.frameLength) else { return }
        copy.frameLength = input.frameLength
        let source = UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList)
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (from, to) in zip(source, destination) {
            let byteCount = min(Int(from.mDataByteSize), Int(to.mDataByteSize))
            if byteCount > 0, let src = from.mData, let dst = to.mData {
                memcpy(dst, src, byteCount)
            }
        }
        let sendableCopy = SendablePCMBuffer(buffer: copy)
        queue.async { [self] in
            let copy = sendableCopy.buffer
            guard failure == nil, let file else { return }
            do {
                if copy.format != converter.inputFormat {
                    try drainConverter(into: file)
                    guard let updated = AVAudioConverter(from: copy.format, to: format) else {
                        failure = UtterError.message("This microphone's audio format is not supported.")
                        return
                    }
                    converter = updated
                }
                let capacity = AVAudioFrameCount(ceil(Double(copy.frameLength) * 16_000 / copy.format.sampleRate)) + 32
                guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
                var supplied = false
                var conversionError: NSError?
                let status = converter.convert(to: output, error: &conversionError) { _, status in
                    if supplied { status.pointee = .noDataNow; return nil }
                    supplied = true; status.pointee = .haveData; return sendableCopy.buffer
                }
                if status == .error {
                    failure = conversionError ?? UtterError.message("Microphone conversion failed.")
                    return
                }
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
            try drainConverter(into: file)
        }
    }

    private func drainConverter(into file: AVAudioFile) throws {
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

@MainActor protocol AudioEngineControlling: AnyObject {
    var notificationObject: AnyObject { get }
    func inputFormat() -> AVAudioFormat
    func outputFormat() -> AVAudioFormat
    func installTap(bufferSize: AVAudioFrameCount, block: @escaping @Sendable (AVAudioPCMBuffer) -> Void)
    func prepareAndStart() throws
    func teardown()
}

@MainActor private final class SystemAudioEngine: AudioEngineControlling {
    private let engine = AVAudioEngine()
    private var tapInstalled = false
    var notificationObject: AnyObject { engine }
    func inputFormat() -> AVAudioFormat { engine.inputNode.inputFormat(forBus: 0) }
    func outputFormat() -> AVAudioFormat { engine.inputNode.outputFormat(forBus: 0) }
    func installTap(bufferSize: AVAudioFrameCount, block: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
        engine.inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: nil) { buffer, _ in
            block(buffer)
        }
        tapInstalled = true
    }
    func prepareAndStart() throws {
        engine.prepare()
        try engine.start()
    }
    func teardown() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.stop()
    }
}

@MainActor final class AudioRecorder: AudioRecording {
    private let makeEngine: () -> any AudioEngineControlling
    private let authorizationStatus: () -> AVAuthorizationStatus
    private var engine: (any AudioEngineControlling)?
    private var configObserver: NSObjectProtocol?
    private var writer: AudioWriter?
    var onLevel: ((Float) -> Void)?
    var onBuffer: AudioBufferHandler?
    var onInterruption: (() -> Void)?

    init(
        makeEngine: @escaping () -> any AudioEngineControlling = { SystemAudioEngine() },
        authorizationStatus: @escaping () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .audio) }
    ) {
        self.makeEngine = makeEngine
        self.authorizationStatus = authorizationStatus
    }

    func start() throws {
        guard authorizationStatus() == .authorized else {
            throw UtterError.message("Allow Microphone access in Settings… before dictating.")
        }
        guard writer == nil else { return }
        let engine = makeEngine()
        let format = try validatedFormat(from: engine)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("utter-\(UUID().uuidString).wav")
        let writer: AudioWriter
        do { writer = try AudioWriter(input: format, url: url, onBuffer: onBuffer) }
        catch { try? FileManager.default.removeItem(at: url); throw error }
        writer.onLevel = { [weak self, weak writer] level in
            Task { @MainActor in
                guard let self, let writer, self.writer === writer else { return }
                self.onLevel?(level)
            }
        }
        self.writer = writer
        do {
            try activate(engine: engine, writer: writer)
        } catch {
            cancel()
            throw error
        }
    }

    func stop() throws -> URL {
        guard let writer else { throw UtterError.message("There is no active recording.") }
        cleanupEngine()
        self.writer = nil
        onLevel?(0)
        do { try writer.finish(); return writer.url }
        catch { try? FileManager.default.removeItem(at: writer.url); throw error }
    }

    func cancel() {
        guard let writer else { cleanupEngine(); return }
        cleanupEngine()
        self.writer = nil
        onLevel?(0)
        _ = try? writer.finish()
        try? FileManager.default.removeItem(at: writer.url)
    }

    private func validatedFormat(from engine: any AudioEngineControlling) throws -> AVAudioFormat {
        let hwFormat = engine.inputFormat()
        let format = engine.outputFormat()
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0,
              format.sampleRate > 0, format.channelCount > 0 else {
            throw UtterError.message("No microphone is available.")
        }
        return format
    }

    private func activate(engine: any AudioEngineControlling, writer: AudioWriter) throws {
        cleanupEngine()
        self.engine = engine
        let engineID = ObjectIdentifier(engine)
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine.notificationObject,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleConfigurationChange(from: engineID)
            }
        }
        engine.installTap(bufferSize: 2048) { [writer] buffer in writer.append(buffer) }
        try engine.prepareAndStart()
    }

    private func handleConfigurationChange(from changedEngineID: ObjectIdentifier) {
        guard let writer, let current = self.engine, ObjectIdentifier(current) == changedEngineID else { return }
        cleanupEngine()
        do {
            let replacement = makeEngine()
            _ = try validatedFormat(from: replacement)
            try activate(engine: replacement, writer: writer)
        } catch {
            cleanupEngine()
            onInterruption?()
        }
    }

    private func cleanupEngine() {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        engine?.teardown()
        engine = nil
    }
}
