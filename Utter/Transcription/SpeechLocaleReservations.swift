import Foundation

@MainActor protocol SpeechAssetInventory {
    var maximumReservedLocales: Int { get }
    func reservedLocales() async -> [Locale]
    func release(_ locale: Locale) async -> Bool
    func install(_ locale: Locale, onProgress: (Progress) -> Void) async throws
}

@MainActor final class SpeechLocaleReservations {
    private let inventory: SpeechAssetInventory
    private let handle: UInt64

    init(inventory: SpeechAssetInventory) {
        self.inventory = inventory
        UtterCoreBridge.ensureThread()
        self.handle = utter_state_reservations_new()
    }

    deinit {
        if handle != 0 {
            UtterCoreBridge.ensureThread()
            _ = utter_state_reservations_free(handle)
        }
    }

    func beginUsing(_ locale: Locale) throws {
        let id = key(locale)
        _ = try UtterCoreBridge.withUTF8(id) { ptr, len in
            try UtterCoreBridge.callBytes(initialCapacity: 256) { out, outLen, outHandle, outStatus in
                utter_state_reservations_begin_using(handle, ptr, len, out, outLen, outHandle, outStatus)
            }
        }
    }

    func endUsing(_ locale: Locale) {
        let id = key(locale)
        UtterCoreBridge.ensureThread()
        UtterCoreBridge.withUTF8(id) { ptr, len in
            _ = utter_state_reservations_end_using(handle, ptr, len)
        }
    }

    func install(_ locale: Locale, onProgress: (Progress) -> Void) async throws {
        _ = try UtterCoreBridge.callBytes(initialCapacity: 256) { out, outLen, outHandle, outStatus in
            utter_state_reservations_begin_install(handle, out, outLen, outHandle, outStatus)
        }
        defer {
            UtterCoreBridge.ensureThread()
            _ = utter_state_reservations_end_install(handle)
        }
        let reserved = await inventory.reservedLocales()
        let encodedReserved = UtterCoreBridge.encodeStringList(reserved.map { key($0) })
        let targetKey = key(locale)
        let maxReserved = UInt64(max(0, inventory.maximumReservedLocales))
        let candidateData = try UtterCoreBridge.withBytes(encodedReserved) { resPtr, resLen in
            try UtterCoreBridge.withUTF8(targetKey) { tgtPtr, tgtLen in
                try UtterCoreBridge.callBytes(initialCapacity: 512) { out, outLen, outHandle, outStatus in
                    utter_state_reservations_select_evictions(
                        handle,
                        resPtr,
                        resLen,
                        tgtPtr,
                        tgtLen,
                        maxReserved,
                        out,
                        outLen,
                        outHandle,
                        outStatus
                    )
                }
            }
        }
        let candidateKeys = UtterCoreBridge.decodeStringList(candidateData)
        if !candidateKeys.isEmpty {
            var count = reserved.count
            for candidateKey in candidateKeys {
                guard count >= inventory.maximumReservedLocales else { break }
                guard let candidate = reserved.first(where: { key($0) == candidateKey }) else { continue }
                try Task.checkCancellation()
                // Block new users across the release await; existing recordings keep their reservation.
                markReleasing(candidateKey)
                defer { unmarkReleasing(candidateKey) }
                let released = await inventory.release(candidate)
                if released { count -= 1 }
            }
            guard count < inventory.maximumReservedLocales else {
                throw UtterError.message("Apple speech language reservations are full. Stop dictation, then retry the download.")
            }
        }
        try Task.checkCancellation()
        // Apple reserves the requested locale automatically, even if the subsequent download fails.
        try await inventory.install(locale, onProgress: onProgress)
    }

    private func markReleasing(_ id: String) {
        UtterCoreBridge.ensureThread()
        UtterCoreBridge.withUTF8(id) { ptr, len in
            _ = utter_state_reservations_mark_releasing(handle, ptr, len)
        }
    }

    private func unmarkReleasing(_ id: String) {
        UtterCoreBridge.ensureThread()
        UtterCoreBridge.withUTF8(id) { ptr, len in
            _ = utter_state_reservations_unmark_releasing(handle, ptr, len)
        }
    }

    private func key(_ locale: Locale) -> String { locale.identifier(.bcp47).lowercased() }
}
