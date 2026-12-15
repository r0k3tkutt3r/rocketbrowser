import Foundation

struct PasswordEntry { var host: String; var username: String; var lastUsed: Date? }
struct PasskeyEntry: Codable, Equatable {
    let id: UUID; let rpID: String; let credentialID: Data; let userHandle: Data
    var userName: String; var displayName: String?; let created: Date; var lastUsed: Date?
}

// (rpID, host, spec answer)
let cases: [(String, String, Bool)] = [
    ("example.com", "login.example.com", true),
    ("EXAMPLE.COM", "login.example.com", true),
    ("com", "example.com", false),
    ("com.", "example.com.", false),
    ("example.com.", "a.b.example.com.", true),
    ("b.example.com.", "a.b.example.com.", true),
    ("co.uk", "bank.co.uk", false),
    ("3.4", "1.2.3.4", false),
    ("1.2.3.4", "1.2.3.4", true),
    ("0.1", "127.0.0.1", false),
    ("localhost", "a.localhost", false),
    ("github.io", "victim.github.io", false),
    ("on.aws", "x.lambda-url.on.aws", false),  // known issue 1 class
    ("io", "x.io", false),
    ("xn--80ak6aa92e.com", "www.xn--80ak6aa92e.com", true),
    ("www.com", "www.com", true),
    ("co.uk", "www.co.uk", false),
    ("github.io", "www.github.io", false),
    ("s3.amazonaws.com", "www.s3.amazonaws.com", false),
    ("blogspot.com", "www.blogspot.com", false),
]
var bad = 0
for (rp, host, want) in cases {
    let got = WebAuthn.isValid(rpID: rp, for: host)
    let mark = got == want ? "ok " : "BAD"
    if got != want { bad += 1 }
    print("\(mark) isValid(rpID: \(rp), for: \(host)) = \(got)   spec: \(want)   registrable(host)=\(SiteMatcher.registrableDomain(of: host))")
}
print("mismatches: \(bad)")
