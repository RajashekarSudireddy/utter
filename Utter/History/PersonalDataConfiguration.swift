import Foundation
import SwiftData

extension PersonalDataStore {
    static func persistentConfiguration(applicationSupportDirectory: URL = .applicationSupportDirectory) throws -> ModelConfiguration {
        let directory = applicationSupportDirectory.appendingPathComponent("com.rajashekar.utter", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return ModelConfiguration(url: directory.appendingPathComponent("PersonalData.store"))
    }
}
