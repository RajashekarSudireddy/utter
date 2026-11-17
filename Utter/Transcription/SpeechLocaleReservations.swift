import Foundation

@MainActor protocol SpeechAssetInventory {
    var maximumReservedLocales: Int { get }
    func reservedLocales() async -> [Locale]
    func release(_ locale: Locale) async -> Bool
    func install(_ locale: Locale, onProgress: (Progress) -> Void) async throws
}

@MainActor final class SpeechLocaleReservations {
    private let inventory: SpeechAssetInventory
    private var users: [String: Int] = [:]
    private var releasing: Set<String> = []
    private var installing = false

    init(inventory: SpeechAssetInventory) { self.inventory = inventory }

    func beginUsing(_ locale: Locale) throws {
        let id = key(locale)
        guard !releasing.contains(id) else {
            throw UtterError.message("Apple speech assets for this language are being changed. Try again.")
        }
        users[id, default: 0] += 1
    }

    func endUsing(_ locale: Locale) {
        let id = key(locale)
        if let count = users[id], count > 1 { users[id] = count - 1 }
        else { users[id] = nil }
    }

    func install(_ locale: Locale, onProgress: (Progress) -> Void) async throws {
        guard !installing else { throw UtterError.message("Another speech asset download is in progress. Try again when it finishes.") }
        installing = true
        defer { installing = false }
        let reserved = await inventory.reservedLocales()
        if !reserved.contains(where: { key($0) == key(locale) }) {
            var count = reserved.count
            for candidate in reserved {
                guard count >= inventory.maximumReservedLocales else { break }
                let id = key(candidate)
                guard users[id] == nil else { continue }
                try Task.checkCancellation()
                // Block new users across the release await; existing recordings keep their reservation.
                releasing.insert(id)
                defer { releasing.remove(id) }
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

    private func key(_ locale: Locale) -> String { locale.identifier(.bcp47).lowercased() }
}
