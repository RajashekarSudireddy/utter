import Darwin
import Foundation

/// Safe, thread-aware Swift bridge to the Blood `utter_core` static library (`libutter_core.a`).
enum UtterCoreBridge {
    private static let threadKey: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key, nil)
        return key
    }()

    static let statusOK: Int32 = 0
    static let statusErrMessage: Int32 = 1
    static let statusErrPermanent: Int32 = 2
    static let statusErrTimeout: Int32 = 3
    static let statusErrInvalidHandle: Int32 = 4
    static let statusErrInvalidInput: Int32 = 5
    static let statusNone: Int32 = 6

    @inline(__always)
    static func ensureThread() {
        if pthread_getspecific(threadKey) == nil {
            _ = utter_rt_thread_enter()
            pthread_setspecific(threadKey, UnsafeRawPointer(bitPattern: 1))
        }
    }

    static var version: UInt32 {
        ensureThread()
        return utter_core_version()
    }

    @inline(__always)
    static func withUTF8<R>(_ string: String, _ body: (UnsafePointer<UInt8>?, Int) throws -> R) rethrows -> R {
        if let result = try string.utf8.withContiguousStorageIfAvailable({ buf in
            try body(buf.baseAddress, buf.count)
        }) {
            return result
        }
        let bytes = Array(string.utf8)
        return try bytes.withUnsafeBufferPointer { buf in
            try body(buf.baseAddress, buf.count)
        }
    }

    @inline(__always)
    static func withBytes<R>(_ bytes: [UInt8], _ body: (UnsafePointer<UInt8>?, Int) throws -> R) rethrows -> R {
        try bytes.withUnsafeBufferPointer { buf in
            try body(buf.baseAddress, buf.count)
        }
    }

    @inline(__always)
    static func withData<R>(_ data: Data, _ body: (UnsafePointer<UInt8>?, Int) throws -> R) rethrows -> R {
        try data.withUnsafeBytes { raw in
            let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return try body(ptr, raw.count)
        }
    }

    /// Invokes a Blood C ABI function using the inline-buffer fast path with automatic `utter_buf_*` overflow.
    static func callOptionalBytes(
        initialCapacity: Int = 512,
        _ invoke: (UnsafeMutablePointer<UInt8>, Int, UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<Int32>) -> Int64
    ) throws -> Data? {
        ensureThread()
        let capacity = max(initialCapacity, 1)
        var overflowHandle: UInt64 = 0
        var status: Int32 = 0
        var payload = Data()
        let written: Int64 = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: capacity) { outBuf in
            let n = invoke(outBuf.baseAddress!, capacity, &overflowHandle, &status)
            if n > 0 {
                payload = Data(bytes: outBuf.baseAddress!, count: Int(n))
            }
            return n
        }

        if written == -1, overflowHandle != 0 {
            defer { _ = utter_buf_free(overflowHandle) }
            let length = Int(utter_buf_len(overflowHandle))
            if length > 0 {
                var full = Data(count: length)
                full.withUnsafeMutableBytes { raw in
                    if let dst = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                        _ = utter_buf_copy(overflowHandle, dst, length)
                    }
                }
                payload = full
            }
        } else if written < -1 {
            let trapCode = utter_rt_last_trap_code()
            if trapCode != 0, let msgPtr = utter_rt_last_trap_msg() {
                throw UtterError.message("Blood core trap (\(trapCode)): \(String(cString: msgPtr))")
            }
            throw UtterError.message("Blood core returned invalid status (\(written)).")
        } else if written == 0, status == statusOK {
            let trapCode = utter_rt_last_trap_code()
            if trapCode != 0, let msgPtr = utter_rt_last_trap_msg() {
                throw UtterError.message("Blood core trap (\(trapCode)): \(String(cString: msgPtr))")
            }
        }

        switch status {
        case statusOK:
            return payload
        case statusNone:
            return nil
        case statusErrPermanent:
            let message = String(decoding: payload, as: UTF8.self)
            throw UtterError.permanent(message.isEmpty ? "Blood core error." : message)
        case statusErrTimeout:
            throw CleanupTimeoutError()
        case statusErrMessage, statusErrInvalidHandle, statusErrInvalidInput:
            let message = String(decoding: payload, as: UTF8.self)
            throw UtterError.message(message.isEmpty ? "Blood core error (\(status))." : message)
        default:
            let message = String(decoding: payload, as: UTF8.self)
            throw UtterError.message(message.isEmpty ? "Unexpected Blood core status (\(status))." : message)
        }
    }

    static func callBytes(
        initialCapacity: Int = 512,
        _ invoke: (UnsafeMutablePointer<UInt8>, Int, UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<Int32>) -> Int64
    ) throws -> Data {
        try callOptionalBytes(initialCapacity: initialCapacity, invoke) ?? Data()
    }

    static func callString(
        initialCapacity: Int = 512,
        _ invoke: (UnsafeMutablePointer<UInt8>, Int, UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<Int32>) -> Int64
    ) throws -> String {
        let data = try callBytes(initialCapacity: initialCapacity, invoke)
        return String(decoding: data, as: UTF8.self)
    }

    static func callOptionalString(
        initialCapacity: Int = 512,
        _ invoke: (UnsafeMutablePointer<UInt8>, Int, UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<Int32>) -> Int64
    ) throws -> String? {
        guard let data = try callOptionalBytes(initialCapacity: initialCapacity, invoke) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func callStringOrFallback(
        fallback: String,
        initialCapacity: Int = 512,
        _ invoke: (UnsafeMutablePointer<UInt8>, Int, UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<Int32>) -> Int64
    ) -> String {
        (try? callString(initialCapacity: initialCapacity, invoke)) ?? fallback
    }

    // MARK: - Binary Framing (matches blood/cabi/src/buf.blood)

    @inline(__always)
    private static func appendU32LE(_ value: UInt32, to bytes: inout [UInt8]) {
        bytes.append(UInt8(truncatingIfNeeded: value))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        bytes.append(UInt8(truncatingIfNeeded: value >> 16))
        bytes.append(UInt8(truncatingIfNeeded: value >> 24))
    }

    @inline(__always)
    private static func readU32LE(_ bytes: UnsafeRawBufferPointer, at offset: inout Int) -> Int? {
        guard offset + 4 <= bytes.count else { return nil }
        let b0 = UInt32(bytes[offset])
        let b1 = UInt32(bytes[offset + 1]) << 8
        let b2 = UInt32(bytes[offset + 2]) << 16
        let b3 = UInt32(bytes[offset + 3]) << 24
        offset += 4
        return Int(b0 | b1 | b2 | b3)
    }

    static func encodeStringList(_ items: [String]) -> [UInt8] {
        var total = 4
        for item in items { total += 4 + item.utf8.count }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(total)
        appendU32LE(UInt32(items.count), to: &bytes)
        for item in items {
            let utf8 = item.utf8
            appendU32LE(UInt32(utf8.count), to: &bytes)
            bytes.append(contentsOf: utf8)
        }
        return bytes
    }

    static func decodeStringList(_ data: Data) -> [String] {
        data.withUnsafeBytes { raw in
            var offset = 0
            guard let count = readU32LE(raw, at: &offset) else { return [] }
            var result: [String] = []
            result.reserveCapacity(count)
            for _ in 0..<count {
                guard let len = readU32LE(raw, at: &offset), offset + len <= raw.count else { break }
                let slice = UnsafeBufferPointer(
                    start: raw.baseAddress?.assumingMemoryBound(to: UInt8.self).advanced(by: offset),
                    count: len
                )
                result.append(String(decoding: slice, as: UTF8.self))
                offset += len
            }
            return result
        }
    }

    static func decodeBytesList(_ data: Data) -> [Data] {
        data.withUnsafeBytes { raw in
            var offset = 0
            guard let count = readU32LE(raw, at: &offset) else { return [] }
            var result: [Data] = []
            result.reserveCapacity(count)
            for _ in 0..<count {
                guard let len = readU32LE(raw, at: &offset), offset + len <= raw.count else { break }
                if len == 0 {
                    result.append(Data())
                } else if let base = raw.baseAddress {
                    result.append(Data(bytes: base.advanced(by: offset), count: len))
                }
                offset += len
            }
            return result
        }
    }

    static func encodeRulePairs(_ rules: [DictionaryReplacer.Rule]) -> [UInt8] {
        var total = 4
        for rule in rules {
            total += 8 + rule.term.utf8.count + rule.replacement.utf8.count
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(total)
        appendU32LE(UInt32(rules.count), to: &bytes)
        for rule in rules {
            let termUTF8 = rule.term.utf8
            appendU32LE(UInt32(termUTF8.count), to: &bytes)
            bytes.append(contentsOf: termUTF8)
            let replUTF8 = rule.replacement.utf8
            appendU32LE(UInt32(replUTF8.count), to: &bytes)
            bytes.append(contentsOf: replUTF8)
        }
        return bytes
    }

    static func toneCode(_ preset: TonePreset) -> UInt8 {
        switch preset {
        case .casual: 0
        case .formal: 1
        case .code: 2
        case .neutral: 3
        }
    }

    static func tonePreset(from code: UInt8) -> TonePreset {
        switch code {
        case 0: .casual
        case 1: .formal
        case 2: .code
        default: .neutral
        }
    }

    static func encodeToneOverrides(_ overrides: [String: TonePreset]) -> [UInt8] {
        var total = 4
        for (bundleID, _) in overrides { total += 5 + bundleID.utf8.count }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(total)
        appendU32LE(UInt32(overrides.count), to: &bytes)
        for (bundleID, preset) in overrides {
            let utf8 = bundleID.utf8
            appendU32LE(UInt32(utf8.count), to: &bytes)
            bytes.append(contentsOf: utf8)
            bytes.append(toneCode(preset))
        }
        return bytes
    }

    static func decodeSttModels(_ data: Data) -> [STTModel] {
        data.withUnsafeBytes { raw in
            var offset = 0
            guard let count = readU32LE(raw, at: &offset) else { return [] }
            var result: [STTModel] = []
            result.reserveCapacity(count)
            for _ in 0..<count {
                guard let idLen = readU32LE(raw, at: &offset), offset + idLen <= raw.count else { break }
                let id = String(
                    decoding: UnsafeBufferPointer(
                        start: raw.baseAddress?.assumingMemoryBound(to: UInt8.self).advanced(by: offset),
                        count: idLen
                    ),
                    as: UTF8.self
                )
                offset += idLen
                guard let nameLen = readU32LE(raw, at: &offset), offset + nameLen <= raw.count else { break }
                let name = String(
                    decoding: UnsafeBufferPointer(
                        start: raw.baseAddress?.assumingMemoryBound(to: UInt8.self).advanced(by: offset),
                        count: nameLen
                    ),
                    as: UTF8.self
                )
                offset += nameLen
                result.append(STTModel(id: id, name: name))
            }
            return result
        }
    }

    static func decodeCleanupModels(_ data: Data) -> [CleanupChatModel] {
        data.withUnsafeBytes { raw in
            var offset = 0
            guard let count = readU32LE(raw, at: &offset) else { return [] }
            var result: [CleanupChatModel] = []
            result.reserveCapacity(count)
            for _ in 0..<count {
                guard let idLen = readU32LE(raw, at: &offset), offset + idLen <= raw.count else { break }
                let id = String(
                    decoding: UnsafeBufferPointer(
                        start: raw.baseAddress?.assumingMemoryBound(to: UInt8.self).advanced(by: offset),
                        count: idLen
                    ),
                    as: UTF8.self
                )
                offset += idLen
                guard let nameLen = readU32LE(raw, at: &offset), offset + nameLen <= raw.count else { break }
                let name = String(
                    decoding: UnsafeBufferPointer(
                        start: raw.baseAddress?.assumingMemoryBound(to: UInt8.self).advanced(by: offset),
                        count: nameLen
                    ),
                    as: UTF8.self
                )
                offset += nameLen
                guard offset < raw.count else { break }
                let flags = raw[offset]
                offset += 1
                let mandatory = (flags & 1) != 0
                let defaultEnabled = (flags & 2) != 0
                let supportsReasoning = (flags & 4) != 0
                let reasoning: CleanupChatModel.Reasoning? = (mandatory || defaultEnabled)
                    ? CleanupChatModel.Reasoning(mandatory: mandatory, default_enabled: defaultEnabled)
                    : nil
                let supportedParams: [String]? = supportsReasoning ? ["reasoning"] : nil
                result.append(CleanupChatModel(
                    id: id,
                    name: name,
                    architecture: CleanupChatModel.Architecture(output_modalities: ["text"]),
                    supported_parameters: supportedParams,
                    reasoning: reasoning
                ))
            }
            return result
        }
    }
}
