import Foundation
import Testing
@testable import Utter

@MainActor private final class FakeSpeechInventory: SpeechAssetInventory {
    let maximumReservedLocales = 2
    var locales = [Locale(identifier: "en-US"), Locale(identifier: "fr-FR")]
    var released: [Locale] = []
    var installed: [Locale] = []
    var failDownload = false
    var onRelease: ((Locale) -> Void)?
    var failedReleases: Set<Locale> = []
    func reservedLocales() async -> [Locale] { locales }
    func release(_ locale: Locale) async -> Bool {
        onRelease?(locale)
        guard !failedReleases.contains(locale) else { return false }
        released.append(locale)
        locales.removeAll { $0 == locale }
        return true
    }
    func install(_ locale: Locale, onProgress: (Progress) -> Void) async throws {
        if !locales.contains(locale) {
            guard locales.count < maximumReservedLocales else { throw UtterError.message("Reservation limit") }
            locales.append(locale)
        }
        if failDownload { throw UtterError.message("Offline") }
        let progress = Progress(totalUnitCount: 1)
        onProgress(progress)
        progress.completedUnitCount = 1
        installed.append(locale)
    }
}

@MainActor struct SpeechLocaleReservationTests {
    private let english = Locale(identifier: "en-US")
    private let french = Locale(identifier: "fr-FR")
    private let german = Locale(identifier: "de-DE")

    @Test func fullInventoryReclaimsIdleLocaleAndRetriesFailedDownloadWithoutEvictingActiveSpeech() async throws {
        let inventory = FakeSpeechInventory(), reservations = SpeechLocaleReservations(inventory: inventory)
        try reservations.beginUsing(Locale(identifier: "en_US"))
        defer { reservations.endUsing(english) }
        inventory.failDownload = true
        do {
            try await reservations.install(german) { _ in }
            Issue.record("Expected offline download failure")
        } catch { #expect(error.localizedDescription == "Offline") }
        #expect(inventory.released == [french])
        #expect(inventory.locales == [english, german])
        inventory.failDownload = false
        var progress: Progress?
        try await reservations.install(german) { progress = $0 }
        #expect(inventory.installed == [german])
        #expect(inventory.released == [french])
        #expect(progress?.fractionCompleted == 1)
    }

    @Test func allActiveReservationsArePreservedAndRetrySucceedsWhenRecordingFinishes() async throws {
        let inventory = FakeSpeechInventory(), reservations = SpeechLocaleReservations(inventory: inventory)
        try reservations.beginUsing(english)
        try reservations.beginUsing(french)
        do {
            try await reservations.install(german) { _ in }
            Issue.record("Expected full active inventory failure")
        } catch { #expect(error.localizedDescription.contains("Stop dictation")) }
        #expect(inventory.released.isEmpty)
        reservations.endUsing(french)
        try await reservations.install(german) { _ in }
        #expect(inventory.released == [french])
        #expect(inventory.installed == [german])
    }

    @Test func alreadyReservedTargetNeedsNoEvictionAtCapacity() async throws {
        let inventory = FakeSpeechInventory(), reservations = SpeechLocaleReservations(inventory: inventory)
        try await reservations.install(french) { _ in }
        #expect(inventory.released.isEmpty)
        #expect(inventory.installed == [french])
    }

    @Test func recordingCannotStartOnLocaleBeingReleased() async throws {
        let inventory = FakeSpeechInventory(), reservations = SpeechLocaleReservations(inventory: inventory)
        var triedToStart = false
        inventory.onRelease = { locale in
            triedToStart = true
            #expect(throws: (any Error).self) { try reservations.beginUsing(locale) }
        }
        try await reservations.install(german) { _ in }
        #expect(triedToStart)
        try reservations.beginUsing(german)
        reservations.endUsing(german)
    }

    @Test func failedReleaseTriesAnotherUnusedLocale() async throws {
        let inventory = FakeSpeechInventory(), reservations = SpeechLocaleReservations(inventory: inventory)
        inventory.failedReleases = [english]
        try await reservations.install(german) { _ in }
        #expect(inventory.released == [french])
        #expect(inventory.installed == [german])
    }
}
