import Foundation
import Observation
import Security

@MainActor @Observable final class AppSettings {
    private let defaults: UserDefaults
    let cleanup: CleanupSettings
    var sttModel: String { didSet { defaults.set(sttModel, forKey: "sttModel") } }
    var hotkey: HotkeyPreset { didSet { defaults.set(hotkey.rawValue, forKey: "hotkey") } }
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        cleanup = CleanupSettings(defaults: defaults)
        sttModel = defaults.string(forKey: "sttModel") ?? "openai/gpt-4o-mini-transcribe"
        hotkey = HotkeyPreset(rawValue: defaults.string(forKey: "hotkey") ?? "") ?? .rightOption
    }
}

struct KeychainStore {
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.rajashekar.utter.openrouter", kSecAttrAccount as String: "api-key"]
    }
    func read() throws -> String {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = result as? Data, let key = String(data: data, encoding: .utf8) else {
            throw UtterError.message("Could not read the OpenRouter key from Keychain (\(status)).")
        }
        return key
    }
    func save(_ key: String) throws {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status) }
            return
        }
        let attributes = [kSecValueData as String: Data(key.utf8)]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query.merging(attributes) { _, new in new }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw failure(added) }
        } else if status != errSecSuccess { throw failure(status) }
    }
    private func failure(_ status: OSStatus) -> UtterError { .message("Could not save the API key in Keychain (\(status)).") }
}
