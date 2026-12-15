import Foundation
func cred(_ host: String, _ user: String, _ pw: String) -> ImportedCredential {
    ImportedCredential(host: host, url: nil, username: user, password: pw, title: nil, notes: nil, otpAuth: nil)
}
let saved = PasswordEntry(host: "a.example", username: "alice")
let savedPW = ["a": "NEWER-saved"]
func show(_ p: PasswordImport.MergePlan) -> String {
    "updates=\(p.updates.map { $0.credential.password }) additions=\(p.additions.map { "\($0.host)/\($0.password)" }) skipped=\(p.skipped) keptSeparately=\(p.keptSeparately)"
}
print("older import over saved:", show(PasswordImport.merge([cred("a.example", "alice", "older")], into: [saved]) { _ in savedPW["a"] }))
print("two passwords, one account, in file:", show(PasswordImport.merge([cred("b.example", "bob", "one"), cred("b.example", "bob", "two")], into: []) { _ in nil }))
print("same, reversed order:", show(PasswordImport.merge([cred("b.example", "bob", "two"), cred("b.example", "bob", "one")], into: []) { _ in nil }))
print("two passwords vs saved account:", show(PasswordImport.merge([cred("a.example", "alice", "x"), cred("a.example", "alice", "y")], into: [saved]) { _ in savedPW["a"] }))
print("exact repeats:", show(PasswordImport.merge([cred("a.example", "alice", "NEWER-saved"), cred("c.example", "c", "p"), cred("c.example", "c", "p")], into: [saved]) { _ in savedPW["a"] }))
for text in ["-----BEGIN KEY-----", "=SUM(A1)", "+1 555", "@handle", "plain", "'quoted already"] {
    let out = PasswordExport.defuse(text)
    print("round trip \(text.debugDescription): \(PasswordImport.undefused(out) == text)")
}
print("username '=x round trip:", PasswordImport.undefused("'=x", usernameColumn: true) == "=x", "| '@alice stays:", PasswordImport.undefused("'@alice", usernameColumn: true))
