import Darwin
import Foundation
import SwiftData

extension PersonalDataStore {
    static func storeURL(applicationSupportDirectory: URL = .applicationSupportDirectory) -> URL {
        applicationSupportDirectory
            .appendingPathComponent("com.rajashekar.utter", isDirectory: true)
            .appendingPathComponent("PersonalData.store")
    }

    static func persistentConfiguration(applicationSupportDirectory: URL = .applicationSupportDirectory) throws -> ModelConfiguration {
        let storeURL = storeURL(applicationSupportDirectory: applicationSupportDirectory)
        let directory = storeURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var dirStat = stat()
        guard lstat(directory.path, &dirStat) == 0, (dirStat.st_mode & S_IFMT) == S_IFDIR else {
            throw UtterError.message("Refusing to use a symbolic link for personal data.")
        }
        guard Darwin.chmod(directory.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var excludedDirectory = directory
        try excludedDirectory.setResourceValues(resourceValues)
        hardenStoreFiles(at: storeURL)
        return ModelConfiguration(url: storeURL)
    }

    static func hardenStoreFiles(at storeURL: URL) {
        guard storeURL.isFileURL, storeURL.path != "/dev/null" else { return }
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true

        let directory = storeURL.deletingLastPathComponent()
        var dirStat = stat()
        if directory.lastPathComponent == "com.rajashekar.utter",
           lstat(directory.path, &dirStat) == 0,
           (dirStat.st_mode & S_IFMT) == S_IFDIR {
            _ = Darwin.chmod(directory.path, 0o700)
            var excludedDirectory = directory
            try? excludedDirectory.setResourceValues(resourceValues)
        }

        for path in [storeURL.path, storeURL.path + "-wal", storeURL.path + "-shm"] {
            var fileStat = stat()
            guard lstat(path, &fileStat) == 0, (fileStat.st_mode & S_IFMT) == S_IFREG else { continue }
            _ = Darwin.chmod(path, 0o600)
            var fileURL = URL(fileURLWithPath: path)
            try? fileURL.setResourceValues(resourceValues)
        }
    }
}
