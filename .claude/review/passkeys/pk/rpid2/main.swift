import Foundation

struct PasswordEntry { var host: String; var username: String; var lastUsed: Date? }
struct PasskeyEntry: Codable, Equatable {
    let id: UUID; let rpID: String; let credentialID: Data; let userHandle: Data
    var userName: String; var displayName: String?; let created: Date; var lastUsed: Date?
}

// (rpID, host, spec answer)
let cases: [(String, String, Bool)] = [("replit.app", "attacker.replit.app", false), ("replit.app", "victim.replit.app", false), ("victim.replit.app", "attacker.replit.app", false)]
var bad = 0
for (rp, host, want) in cases {
    let got = WebAuthn.isValid(rpID: rp, for: host)
    let mark = got == want ? "ok " : "BAD"
    if got != want { bad += 1 }
    print("\(mark) isValid(rpID: \(rp), for: \(host)) = \(got)   spec: \(want)   registrable(host)=\(SiteMatcher.registrableDomain(of: host))")
}
print("mismatches: \(bad)")
