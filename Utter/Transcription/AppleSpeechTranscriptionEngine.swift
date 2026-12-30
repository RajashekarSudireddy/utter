import Accelerate
@preconcurrency import AVFoundation
import Observation
import Speech

enum AppleSpeechAvailability: Equatable, Sendable {
    case ready(Locale), needsDownload(Locale), unavailable(String)
    var notice: String? {
        switch self {
        case .ready: nil
        case .needsDownload: "Apple speech assets are missing. Download them in Settings. Using OpenRouter."
        case .unavailable(let reason): "\(reason) Using OpenRouter."
        }
    }
}

@MainActor protocol AppleSpeechProviding: Sendable {
    func availability(language: String) async -> AppleSpeechAvailability
    func fastAvailability(language: String) async -> AppleSpeechAvailability
    func prewarm(language: String)
    var preferredLiveAudioFormat: AVAudioFormat? { get }
    func install(language: String, onProgress: (Progress) -> Void) async throws
    func transcribe(buffers: AsyncThrowingStream<AVAudioPCMBuffer, Error>, locale: Locale, hints: [String]) async throws -> String
}

extension AppleSpeechProviding {
    func fastAvailability(language: String) async -> AppleSpeechAvailability {
        await availability(language: language)
    }
    func prewarm(language: String) {}
    var preferredLiveAudioFormat: AVAudioFormat? { nil }
}

private struct SendableAudioStream: @unchecked Sendable {
    let stream: AsyncThrowingStream<AVAudioPCMBuffer, Error>
}

private struct PreparedSpeechSession: @unchecked Sendable {
    let localeKey: String
    let transcriber: SpeechTranscriber
    let analyzer: SpeechAnalyzer
    let format: AVAudioFormat
}

/// SpeechAnalyzer transcribers require microphone access, not SFSpeechRecognizer authorization.
@MainActor final class AppleSpeechTranscriptionEngine: AppleSpeechProviding {
    nonisolated private static let naturalMono16kFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )

    private let reservations = SpeechLocaleReservations(inventory: SystemSpeechAssetInventory())
    private var availabilityCache: [String: AppleSpeechAvailability] = [:]
    private var formatCache: [String: AVAudioFormat] = [:]
    private var preparedSession: PreparedSpeechSession?
    private var prewarmTask: (localeKey: String, task: Task<PreparedSpeechSession?, Never>)?
    private(set) var preferredLiveAudioFormat: AVAudioFormat?

    static func unsupportedLanguageMessage(for requested: Locale, displayLocale: Locale = .current) -> String {
        let name = displayLocale.localizedString(forIdentifier: requested.identifier) ?? requested.identifier
        return "Apple live speech does not support \(name)."
    }

    func invalidateCache() {
        availabilityCache.removeAll()
        formatCache.removeAll()
        discardPreparedSession()
    }

    func availability(language: String) async -> AppleSpeechAvailability {
        let result = await queryAvailability(language: language)
        availabilityCache[cacheKey(for: language)] = result
        if case .ready(let locale) = result {
            let lKey = localeKey(locale)
            if let cachedFormat = formatCache[lKey] {
                preferredLiveAudioFormat = cachedFormat
            }
        }
        return result
    }

    func fastAvailability(language: String) async -> AppleSpeechAvailability {
        let key = cacheKey(for: language)
        if let cached = availabilityCache[key], case .ready = cached {
            return cached
        }
        return await availability(language: language)
    }

    func prewarm(language: String) {
        guard !AppModel.isRunningTests else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let status = await self.fastAvailability(language: language)
            guard case .ready(let locale) = status else { return }
            self.schedulePrewarm(for: locale)
        }
    }

    func install(language: String, onProgress: (Progress) -> Void) async throws {
        discardPreparedSession()
        let status = await availability(language: language)
        let locale: Locale
        switch status {
        case .ready: return
        case .needsDownload(let supported): locale = supported
        case .unavailable(let reason): throw UtterError.message(reason)
        }
        try await reservations.install(locale, onProgress: onProgress)
        availabilityCache[cacheKey(for: language)] = .ready(locale)
        schedulePrewarm(for: locale)
    }

    func transcribe(buffers: AsyncThrowingStream<AVAudioPCMBuffer, Error>, locale: Locale, hints: [String]) async throws -> String {
        try reservations.beginUsing(locale)
        defer { reservations.endUsing(locale) }

        let lKey = localeKey(locale)
        var session = await takePreparedSession(for: lKey)
        if session == nil {
            let transcriber = makeTranscriber(locale)
            let knownInstalled = availabilityCache.values.contains {
                if case .ready(let cachedLocale) = $0 { return localeKey(cachedLocale) == lKey }
                return false
            }
            if !knownInstalled {
                guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
                    throw UtterError.message("On-device speech assets are not installed. Download speech assets for your language in Settings…, then try again.")
                }
            }
            let format: AVAudioFormat
            if let cachedFormat = formatCache[lKey] {
                format = cachedFormat
            } else {
                guard let resolved = await SpeechAnalyzer.bestAvailableAudioFormat(
                    compatibleWith: [transcriber],
                    considering: Self.naturalMono16kFormat
                ) else {
                    throw UtterError.message("Apple speech has no compatible audio format.")
                }
                formatCache[lKey] = resolved
                preferredLiveAudioFormat = resolved
                format = resolved
            }
            let analyzer = SpeechAnalyzer(
                modules: [transcriber],
                options: .init(priority: .userInitiated, modelRetention: .processLifetime)
            )
            try await analyzer.prepareToAnalyze(in: format)
            session = PreparedSpeechSession(localeKey: lKey, transcriber: transcriber, analyzer: analyzer, format: format)
        }

        guard let activeSession = session else {
            throw UtterError.message("Apple speech could not prepare analysis.")
        }
        preferredLiveAudioFormat = activeSession.format
        let sendableBuffers = SendableAudioStream(stream: buffers)
        let transcript = try await Self.runAnalysis(session: activeSession, buffers: sendableBuffers)
        // Re-prepare a standby analyzer off the critical path so the next dictation starts instantly.
        if !AppModel.isRunningTests {
            schedulePrewarm(for: locale)
        }
        return transcript
    }

    nonisolated private static func runAnalysis(
        session: PreparedSpeechSession,
        buffers: SendableAudioStream
    ) async throws -> String {
        let bufferStream = buffers.stream
        let transcriber = session.transcriber
        let analyzer = session.analyzer
        let format = session.format
        let input = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(1024))
        func submit(_ buffer: AVAudioPCMBuffer) throws {
            if case .dropped = input.continuation.yield(AnalyzerInput(buffer: buffer)) {
                throw UtterError.message("Apple speech analysis could not keep up with the microphone.")
            }
        }
        let results = Task.detached(priority: .userInitiated) {
            var text = ""
            for try await result in transcriber.results where result.isFinal {
                text += String(result.text.characters)
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                try await analyzer.start(inputSequence: input.stream)
                var converter: SpeechAudioConverter?
                for try await buffer in bufferStream {
                    try Task.checkCancellation()
                    if buffer.format == format {
                        try submit(buffer)
                    } else {
                        let activeConverter = try converter ?? SpeechAudioConverter(input: buffer.format, output: format)
                        converter = activeConverter
                        for output in try activeConverter.convert(buffer) { try submit(output) }
                    }
                }
                if let converter {
                    for tail in try converter.convert(nil) { try submit(tail) }
                }
                input.continuation.finish()
                try Task.checkCancellation()
                // Drain all submitted input before reading final text, including the last syllable.
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                try Task.checkCancellation()
                let transcript = try await results.value
                try Task.checkCancellation()
                return transcript
            } catch {
                input.continuation.finish()
                await analyzer.cancelAndFinishNow()
                results.cancel()
                _ = await results.result
                throw error
            }
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    private func queryAvailability(language: String) async -> AppleSpeechAvailability {
        guard SpeechTranscriber.isAvailable else { return .unavailable("Apple live speech is unavailable on this Mac.") }
        let requested = language.isEmpty ? Locale.current : Locale(identifier: language)
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            return .unavailable(Self.unsupportedLanguageMessage(for: requested))
        }
        let module = makeTranscriber(locale)
        return await AssetInventory.status(forModules: [module]) == .installed ? .ready(locale) : .needsDownload(locale)
    }

    private func schedulePrewarm(for locale: Locale) {
        let lKey = localeKey(locale)
        if preparedSession?.localeKey == lKey { return }
        if prewarmTask?.localeKey == lKey { return }
        discardPreparedSession()
        let cachedFormat = formatCache[lKey]
        let task = Task.detached(priority: .userInitiated) { () -> PreparedSpeechSession? in
            let transcriber = makeTranscriber(locale)
            let format: AVAudioFormat
            if let cachedFormat {
                format = cachedFormat
            } else if let resolved = await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: [transcriber],
                considering: Self.naturalMono16kFormat
            ) {
                format = resolved
            } else {
                return nil
            }
            if Task.isCancelled { return nil }
            let analyzer = SpeechAnalyzer(
                modules: [transcriber],
                options: .init(priority: .userInitiated, modelRetention: .processLifetime)
            )
            do {
                try await analyzer.prepareToAnalyze(in: format)
                if Task.isCancelled {
                    await analyzer.cancelAndFinishNow()
                    return nil
                }
                return PreparedSpeechSession(localeKey: lKey, transcriber: transcriber, analyzer: analyzer, format: format)
            } catch {
                await analyzer.cancelAndFinishNow()
                return nil
            }
        }
        prewarmTask = (lKey, task)
        Task { @MainActor [weak self] in
            let result = await task.value
            guard let self else {
                if let result { await result.analyzer.cancelAndFinishNow() }
                return
            }
            if self.prewarmTask?.localeKey == lKey {
                self.prewarmTask = nil
            }
            guard let result else { return }
            self.formatCache[lKey] = result.format
            self.preferredLiveAudioFormat = result.format
            if self.preparedSession == nil {
                self.preparedSession = result
            } else {
                await result.analyzer.cancelAndFinishNow()
            }
        }
    }

    private func takePreparedSession(for lKey: String) async -> PreparedSpeechSession? {
        if let prepared = preparedSession, prepared.localeKey == lKey {
            preparedSession = nil
            return prepared
        }
        if let inFlight = prewarmTask, inFlight.localeKey == lKey {
            prewarmTask = nil
            if let ready = await inFlight.task.value {
                // Clear preparedSession in case the completion handler already stored it.
                if preparedSession?.analyzer === ready.analyzer {
                    preparedSession = nil
                }
                formatCache[lKey] = ready.format
                preferredLiveAudioFormat = ready.format
                return ready
            }
        }
        discardPreparedSession()
        return nil
    }

    private func discardPreparedSession() {
        if let inFlight = prewarmTask {
            inFlight.task.cancel()
            prewarmTask = nil
        }
        if let existing = preparedSession {
            preparedSession = nil
            Task.detached { await existing.analyzer.cancelAndFinishNow() }
        }
    }

    private func cacheKey(for language: String) -> String {
        language.isEmpty ? "auto:\(Locale.current.identifier)" : language.lowercased()
    }

    private func localeKey(_ locale: Locale) -> String {
        locale.identifier(.bcp47).lowercased()
    }
}

private func makeTranscriber(_ locale: Locale) -> SpeechTranscriber {
    SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
}

@MainActor private struct SystemSpeechAssetInventory: SpeechAssetInventory {
    var maximumReservedLocales: Int { AssetInventory.maximumReservedLocales }
    func reservedLocales() async -> [Locale] { await AssetInventory.reservedLocales }
    func release(_ locale: Locale) async -> Bool { await AssetInventory.release(reservedLocale: locale) }
    func install(_ locale: Locale, onProgress: (Progress) -> Void) async throws {
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [makeTranscriber(locale)]) {
            onProgress(request.progress)
            try await request.downloadAndInstall()
        }
    }
}

/// AnalyzerInputConverter is macOS 27-only; this keeps live input compatible with macOS 26.
final class SpeechAudioConverter {
    private let converter: AVAudioConverter?
    private let output: AVAudioFormat
    private let fastFloatToInt16: Bool
    private var scratch: [Float] = []

    init(input: AVAudioFormat, output: AVAudioFormat) throws {
        self.output = output
        let isSameRateMonoFloatToInt16 = input.sampleRate == output.sampleRate
            && input.channelCount == 1 && output.channelCount == 1
            && input.commonFormat == .pcmFormatFloat32
            && output.commonFormat == .pcmFormatInt16
        self.fastFloatToInt16 = isSameRateMonoFloatToInt16
        if input == output || isSameRateMonoFloatToInt16 {
            self.converter = nil
        } else {
            guard let converter = AVAudioConverter(from: input, to: output) else {
                throw UtterError.message("Apple speech audio conversion is unavailable.")
            }
            self.converter = converter
        }
    }

    func convert(_ buffer: AVAudioPCMBuffer?) throws -> [AVAudioPCMBuffer] {
        if fastFloatToInt16 {
            guard let buffer, buffer.frameLength > 0 else { return [] }
            let count = Int(buffer.frameLength)
            guard let src = buffer.floatChannelData?[0],
                  let result = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: buffer.frameLength),
                  let dst = result.int16ChannelData?[0] else {
                throw UtterError.message("Could not allocate Apple speech audio.")
            }
            result.frameLength = buffer.frameLength
            var low: Float = -1.0
            var high: Float = 1.0
            var scale: Float = 32767.0
            if scratch.count < count {
                scratch = [Float](repeating: 0, count: count)
            }
            vDSP_vclip(src, 1, &low, &high, &scratch, 1, vDSP_Length(count))
            vDSP_vsmul(scratch, 1, &scale, &scratch, 1, vDSP_Length(count))
            vDSP_vfixr16(scratch, 1, dst, 1, vDSP_Length(count))
            return [result]
        }
        guard let converter else {
            if let buffer, buffer.frameLength > 0 { return [buffer] }
            return []
        }
        var converted: [AVAudioPCMBuffer] = []
        var supplied = false
        let capacity = buffer.map { AVAudioFrameCount(ceil(Double($0.frameLength) * output.sampleRate / $0.format.sampleRate)) + 64 } ?? 4096
        var status: AVAudioConverterOutputStatus = .haveData
        while status == .haveData {
            guard let result = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else {
                throw UtterError.message("Could not allocate Apple speech audio.")
            }
            var error: NSError?
            status = converter.convert(to: result, error: &error) { _, inputStatus in
                guard let buffer else { inputStatus.pointee = .endOfStream; return nil }
                if supplied { inputStatus.pointee = .noDataNow; return nil }
                supplied = true; inputStatus.pointee = .haveData; return buffer
            }
            if status == .error { throw error ?? UtterError.message("Apple speech audio conversion failed.") }
            if result.frameLength > 0 { converted.append(result) }
        }
        return converted
    }
}

@MainActor @Observable final class SpeechAssetSettings {
    private let provider: AppleSpeechProviding
    private(set) var availability: AppleSpeechAvailability = .unavailable("Checking Apple speech availability.")
    private(set) var progress: Progress?
    private(set) var downloading = false
    private(set) var errorMessage: String?
    private var generation = UUID()
    init(provider: AppleSpeechProviding) { self.provider = provider }
    func refresh(language: String) async {
        errorMessage = nil
        await updateAvailability(language: language)
    }
    private func updateAvailability(language: String) async {
        let token = UUID(); generation = token
        let status = await provider.availability(language: language)
        guard generation == token, !Task.isCancelled else { return }
        availability = status
        if case .ready = status { errorMessage = nil }
    }
    func download(language: String) async {
        guard !downloading else { return }
        downloading = true; errorMessage = nil
        defer { downloading = false; progress = nil }
        var failure: String?
        do { try await provider.install(language: language) { progress = $0 } }
        catch { failure = error.localizedDescription }
        await updateAvailability(language: language)
        if case .ready = availability {
            errorMessage = nil
        } else if let failure {
            errorMessage = failure
        }
    }
}
