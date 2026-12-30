import Darwin
import Foundation
import Observation

protocol APIKeyStorage {
    func read() throws -> String
    func save(_ key: String) throws
}

struct FileAPIKeyStorage: APIKeyStorage, Sendable {
    let fileURL: URL

    init(applicationSupportDirectory: URL = .applicationSupportDirectory) {
        fileURL = applicationSupportDirectory
            .appendingPathComponent("com.rajashekar.utter", isDirectory: true)
            .appendingPathComponent("openrouter-key")
    }

    func read() throws -> String {
        let fd = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            let code = errno
            if code == ENOENT { return "" }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        defer { _ = Darwin.close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw UtterError.message("Refusing to read a non-regular OpenRouter API key file.")
        }
        if (info.st_mode & 0o077) != 0 {
            _ = fchmod(fd, 0o600)
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes { rawBuffer in
                Darwin.read(fd, rawBuffer.baseAddress!, rawBuffer.count)
            }
            if count > 0 {
                data.append(buffer, count: count)
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return APIKeyStore.normalize(text)
    }

    func save(_ key: String) throws {
        let key = APIKeyStore.normalize(key)
        let manager = FileManager.default
        if key.isEmpty {
            if Darwin.unlink(fileURL.path) != 0, errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return
        }

        let directory = fileURL.deletingLastPathComponent()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var dirStat = stat()
        guard lstat(directory.path, &dirStat) == 0, (dirStat.st_mode & S_IFMT) == S_IFDIR else {
            throw UtterError.message("Refusing to use a symbolic link for application data.")
        }
        guard Darwin.chmod(directory.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var excludedDirectory = directory
        try excludedDirectory.setResourceValues(resourceValues)

        let temporary = directory.appendingPathComponent(".openrouter-key-\(UUID().uuidString)")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = Darwin.unlink(temporary.path) }

        var closed = false
        do {
            guard fchmod(fd, 0o600) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let bytes = Array(key.utf8)
            var written = 0
            while written < bytes.count {
                let count = bytes.withUnsafeBytes { rawBuffer in
                    Darwin.write(fd, rawBuffer.baseAddress!.advanced(by: written), bytes.count - written)
                }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                written += count
            }
            closed = true
            guard Darwin.close(fd) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            if !closed { _ = Darwin.close(fd) }
            throw error
        }

        var excludedTemporary = temporary
        try excludedTemporary.setResourceValues(resourceValues)
        // Rename publishes the complete, already-private, backup-excluded file atomically.
        guard Darwin.rename(temporary.path, fileURL.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var excludedFile = fileURL
        try excludedFile.setResourceValues(resourceValues)
    }
}

/// Shared by Settings and both engines; successful reads are cached in memory while transient read failures retry.
@MainActor @Observable final class APIKeyStore {
    private let storage: any APIKeyStorage
    private var cachedKey: String?

    init(storage: any APIKeyStorage = FileAPIKeyStorage()) {
        self.storage = storage
        cachedKey = try? Self.normalize(storage.read())
    }

    var hasKey: Bool {
        (try? !read().isEmpty) ?? false
    }

    func read() throws -> String {
        if let cachedKey { return cachedKey }
        let key = try Self.normalize(storage.read())
        cachedKey = key
        return key
    }

    func save(_ key: String) throws {
        let key = Self.normalize(key)
        try storage.save(key)
        cachedKey = key
    }

    nonisolated static func normalize(_ key: String) -> String {
        UtterCoreBridge.withUTF8(key) { ptr, len in
            UtterCoreBridge.callStringOrFallback(fallback: "", initialCapacity: max(len, 128)) { out, outLen, outHandle, outStatus in
                utter_state_normalize_api_key(ptr, len, out, outLen, outHandle, outStatus)
            }
        }
    }
}
