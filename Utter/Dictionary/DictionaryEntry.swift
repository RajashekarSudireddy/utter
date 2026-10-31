import Foundation
import SwiftData

@Model final class DictionaryEntry {
    @Attribute(.unique) var id: UUID
    var term: String
    var replacement: String?
    var createdAt: Date

    init(id: UUID = UUID(), term: String, replacement: String? = nil, createdAt: Date = Date()) {
        self.id = id; self.term = term; self.replacement = replacement; self.createdAt = createdAt
    }
}
