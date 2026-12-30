import Accelerate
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
    private static let levelThrottleInterval: TimeInterval = 0.05 // ~20 Hz max UI updates
    private static let levelMinimumDelta: Float = 0.015

    let queue = DispatchQueue(label: "com.rajashekar.utter.audio", qos: .userInitiated)
    let url: URL
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private let format: AVAudioFormat
    private let writeToFile: Bool
    private var failure: Error?
    private var lastLevelReportTime: TimeInterval = 0
    private var lastReportedLevel: Float = -1
    var onLevel: ((Float) -> Void)?
    let onBuffer: AudioBufferHandler?

    init(
        input: AVAudioFormat,
        url: URL,
        onBuffer: AudioBufferHandler? = nil,
        writeToFile: Bool = true,
        liveFormat: AVAudioFormat? = nil
    ) throws {
        self.url = url
        self.onBuffer = onBuffer
        self.writeToFile = writeToFile
        let targetFormat: AVAudioFormat
        if !writeToFile, let liveFormat {
            targetFormat = liveFormat
        } else {
            guard let mono16k = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 16_000,
                channels: 1,
                interleaved: false
            ) else {
                throw UtterError.message("This microphone's audio format is not supported.")
            }
            targetFormat = mono16k
        }
        self.format = targetFormat
        if input == targetFormat {
            self.converter = nil
        } else {
            guard let converter = AVAudioConverter(from: input, to: targetFormat) else {
                throw UtterError.message("This microphone's audio format is not supported.")
            }
            self.converter = converter
        }
        if writeToFile {
            file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ], commonFormat: .pcmFormatFloat32, interleaved: false)
        } else {
            file = nil
        }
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
            guard failure == nil else { return }
            if writeToFile && file == nil { return }
            do {
                let output: AVAudioPCMBuffer
                if copy.format == format {
                    if let activeConverter = converter {
                        try drainConverter(activeConverter)
                        converter = nil
                    }
                    output = copy
                } else {
                    if let activeConverter = converter, copy.format != activeConverter.inputFormat {
                        try drainConverter(activeConverter)
                        guard let updated = AVAudioConverter(from: copy.format, to: format) else {
                            failure = UtterError.message("This microphone's audio format is not supported.")
                            return
                        }
                        converter = updated
                    } else if converter == nil {
                        guard let updated = AVAudioConverter(from: copy.format, to: format) else {
                            failure = UtterError.message("This microphone's audio format is not supported.")
                            return
                        }
                        converter = updated
                    }
                    guard let activeConverter = converter else { return }
                    let capacity = AVAudioFrameCount(ceil(Double(copy.frameLength) * format.sampleRate / copy.format.sampleRate)) + 32
                    guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
                    var supplied = false
                    var conversionError: NSError?
                    let status = activeConverter.convert(to: converted, error: &conversionError) { _, status in
                        if supplied { status.pointee = .noDataNow; return nil }
                        supplied = true; status.pointee = .haveData; return sendableCopy.buffer
                    }
                    if status == .error {
                        failure = conversionError ?? UtterError.message("Microphone conversion failed.")
                        return
                    }
                    output = converted
                }
                if output.frameLength > 0 {
                    if let file {
                        try file.write(from: output)
                    }
                    onBuffer?(output)
                    reportLevelIfNeeded(from: output.floatChannelData != nil ? output : copy)
                }
            } catch { failure = error }
        }
    }

    func finish() throws {
        try queue.sync {
            defer { file = nil }
            if let failure { throw failure }
            // Drain the resampler so the final syllable is not truncated.
            if let activeConverter = converter {
                try drainConverter(activeConverter)
            }
        }
    }

    func cancelAndDeleteAsync() {
        let fileURL = url
        let shouldDelete = writeToFile
        queue.async { [self] in
            file = nil
            converter = nil
            if shouldDelete {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    private func reportLevelIfNeeded(from buffer: AVAudioPCMBuffer) {
        guard let onLevel else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastLevelReportTime >= Self.levelThrottleInterval else { return }
        let count = Int(buffer.frameLength)
        guard count > 0, let samples = buffer.floatChannelData?[0] else { return }
        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(count))
        let level = min(1, rms * 6)
        guard abs(level - lastReportedLevel) >= Self.levelMinimumDelta else { return }
        lastLevelReportTime = now
        lastReportedLevel = level
        onLevel(level)
    }

    private func drainConverter(_ activeConverter: AVAudioConverter) throws {
        var status: AVAudioConverterOutputStatus = .haveData
        while status == .haveData {
            guard let tail = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048) else { return }
            var error: NSError?
            status = activeConverter.convert(to: tail, error: &error) { _, inputStatus in
                inputStatus.pointee = .endOfStream
                return nil
            }
            if let error { throw error }
            if tail.frameLength > 0 {
                if let file {
                    try file.write(from: tail)
                }
                onBuffer?(tail)
            }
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
    var shouldRecordToFile: (() -> Bool)?
    var preferredLiveFormat: (() -> AVAudioFormat?)?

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
        let writeToFile = shouldRecordToFile?() ?? true
        let liveFormat = writeToFile ? nil : preferredLiveFormat?()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("utter-\(UUID().uuidString).wav")
        let writer: AudioWriter
        do {
            writer = try AudioWriter(
                input: format,
                url: url,
                onBuffer: onBuffer,
                writeToFile: writeToFile,
                liveFormat: liveFormat
            )
        } catch {
            if writeToFile { try? FileManager.default.removeItem(at: url) }
            throw error
        }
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
        writer.cancelAndDeleteAsync()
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
        engine.installTap(bufferSize: 1024) { [writer] buffer in writer.append(buffer) }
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
