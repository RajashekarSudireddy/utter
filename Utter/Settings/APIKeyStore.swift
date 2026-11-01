import Darwin
import Foundation
import Observation

protocol APIKeyStorage {
    func read() throws -> String
    func save(_ key: String) throws
}

struct FileAPIKeyStorage: APIKeyStorage {
    let fileURL: URL

    init(applicationSupportDirectory: URL = .applicationSupportDirectory) {
        fileURL = applicationSupportDirectory
            .appendingPathComponent("com.rajashekar.utter", isDirectory: true)
            .appendingPathComponent("openrouter-key")
    }

    func read() throws -> String {
        do { return try String(contentsOf: fileURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) }
        catch CocoaError.fileReadNoSuchFile { return "" }
    }

    func save(_ key: String) throws {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let manager = FileManager.default
        if key.isEmpty {
            do { try manager.removeItem(at: fileURL) }
            catch CocoaError.fileNoSuchFile { }
            return
        }

        let directory = fileURL.deletingLastPathComponent()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let temporary = directory.appendingPathComponent(".openrouter-key-\(UUID())")
        guard manager.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw UtterError.message("Could not save the OpenRouter API key.")
        }
        defer { try? manager.removeItem(at: temporary) }
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data(key.utf8))
        try handle.close()
        // Rename publishes the complete, already-private file atomically, including replacements.
        guard rename(temporary.path, fileURL.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

/// Shared by Settings and both engines; persistence is read only once, at launch.
@MainActor @Observable final class APIKeyStore {
    private let storage: any APIKeyStorage
    private var cachedKey: Result<String, any Error>

    init(storage: any APIKeyStorage = FileAPIKeyStorage()) {
        self.storage = storage
        cachedKey = Result { try storage.read().trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    func read() throws -> String { try cachedKey.get() }

    func save(_ key: String) throws {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        try storage.save(key)
        cachedKey = .success(key)
    }
}
