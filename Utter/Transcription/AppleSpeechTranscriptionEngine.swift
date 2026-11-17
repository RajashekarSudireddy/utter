@preconcurrency import AVFoundation
import Speech
import Observation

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
    func install(language: String, onProgress: (Progress) -> Void) async throws
    func transcribe(buffers: AsyncThrowingStream<AVAudioPCMBuffer, Error>, locale: Locale, hints: [String]) async throws -> String
}

/// SpeechAnalyzer transcribers require microphone access, not SFSpeechRecognizer authorization.
@MainActor final class AppleSpeechTranscriptionEngine: AppleSpeechProviding {
    private let reservations = SpeechLocaleReservations(inventory: SystemSpeechAssetInventory())

    static func unsupportedLanguageMessage(for requested: Locale, displayLocale: Locale = .current) -> String {
        let name = displayLocale.localizedString(forIdentifier: requested.identifier) ?? requested.identifier
        return "Apple live speech does not support \(name)."
    }

    func availability(language: String) async -> AppleSpeechAvailability {
        guard SpeechTranscriber.isAvailable else { return .unavailable("Apple live speech is unavailable on this Mac.") }
        let requested = language.isEmpty ? Locale.current : Locale(identifier: language)
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            return .unavailable(Self.unsupportedLanguageMessage(for: requested))
        }
        let module = makeTranscriber(locale)
        return await AssetInventory.status(forModules: [module]) == .installed ? .ready(locale) : .needsDownload(locale)
    }

    func install(language: String, onProgress: (Progress) -> Void) async throws {
        let status = await availability(language: language)
        let locale: Locale
        switch status {
        case .ready: return
        case .needsDownload(let supported): locale = supported
        case .unavailable(let reason): throw UtterError.message(reason)
        }
        try await reservations.install(locale, onProgress: onProgress)
    }

    func transcribe(buffers: AsyncThrowingStream<AVAudioPCMBuffer, Error>, locale: Locale, hints: [String]) async throws -> String {
        try reservations.beginUsing(locale)
        defer { reservations.endUsing(locale) }
        let transcriber = makeTranscriber(locale)
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
            throw UtterError.message("On-device speech assets are not installed. Download speech assets for your language in Setup or Settings, then try again.")
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: .init(priority: .high, modelRetention: .processLifetime))
        // Apple documents contextualStrings for DictationTranscriber only; use cleanup/replacements for hints.
        let input = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(1024))
        func submit(_ buffer: AVAudioPCMBuffer) throws {
            if case .dropped = input.continuation.yield(AnalyzerInput(buffer: buffer)) {
                throw UtterError.message("Apple speech analysis could not keep up with the microphone.")
            }
        }
        let results = Task {
            var text = ""
            for try await result in transcriber.results where result.isFinal {
                text += String(result.text.characters)
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return try await withTaskCancellationHandler {
            do {
                guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
                    throw UtterError.message("Apple speech has no compatible audio format.")
                }
                try await analyzer.prepareToAnalyze(in: format)
                try Task.checkCancellation()
                try await analyzer.start(inputSequence: input.stream)
                var converter: SpeechAudioConverter?
                for try await buffer in buffers {
                    try Task.checkCancellation()
                    let activeConverter = try converter ?? SpeechAudioConverter(input: buffer.format, output: format)
                    converter = activeConverter
                    for output in try activeConverter.convert(buffer) { try submit(output) }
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
    private let converter: AVAudioConverter
    private let output: AVAudioFormat
    init(input: AVAudioFormat, output: AVAudioFormat) throws {
        guard let converter = AVAudioConverter(from: input, to: output) else {
            throw UtterError.message("Apple speech audio conversion is unavailable.")
        }
        self.converter = converter; self.output = output
    }
    func convert(_ buffer: AVAudioPCMBuffer?) throws -> [AVAudioPCMBuffer] {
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
