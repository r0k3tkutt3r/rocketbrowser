import Foundation
struct PasswordEntry { var host: String; var username: String; var lastUsed: Date? }
for s in ["http://127.0.0.1.evil.com/", "http://localhost.evil.com/", "http://0.0.0.0/", "http://[::1]:8000/", "http://[::1]/",
          "http://127.1/", "http://2130706433/", "http://foo.localhost/", "http://localhost./", "http://127.0.0.2/"] {
    let u = URL(string: s)!; let h = SiteMatcher.host(from: u) ?? "nil"
    print(s, "host=\(h)", "isLoopback=\(SiteMatcher.isLoopback(h))")
}
