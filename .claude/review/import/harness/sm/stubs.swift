import Foundation
// Harness-only copies of the types the files under test reference from PasswordVault.swift.
struct PasswordEntry: Codable, Equatable {
    let id: UUID
    var host: String
    var url: String?
    var username: String
    var title: String?
    var created: Date
    var modified: Date
    var lastUsed: Date?
    init(id: UUID = UUID(), host: String, url: String? = nil, username: String, title: String? = nil,
         created: Date = Date(), modified: Date = Date(), lastUsed: Date? = nil) {
        self.id = id; self.host = host; self.url = url; self.username = username; self.title = title
        self.created = created; self.modified = modified; self.lastUsed = lastUsed
    }
}
struct PasswordSecret: Codable, Equatable {
    var password: String
    var notes: String?
    var otpAuth: String?
}
struct VaultSecrets {
    var byID: [String: PasswordSecret] = [:]
    subscript(id: UUID) -> PasswordSecret? { byID[id.uuidString] }
}
