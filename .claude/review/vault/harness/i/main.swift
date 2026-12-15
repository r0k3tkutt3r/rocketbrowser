import AppKit
_ = NSApplication.shared
let dir = FileManager.default.currentDirectoryPath + "/harness/i/out"
try? FileManager.default.removeItem(atPath: dir)
try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
let url = URL(fileURLWithPath: dir + "/v.vault")
let s = mkStore(url, lockAfter: 3600)
_ = run { s.setUp(completion: $0) }
let e = PasswordEntry(host: "a.example", username: "u")
_ = run { s.add(e, secret: PasswordSecret(password: "p"), reason: "", completion: $0) }
s.lockNow()
print("control, plain unlock:", run { s.password(for: e.id, reason: "", completion: $0) }.map { _ in "ok" }, "isUnlocked:", s.isUnlocked)
s.lockNow()
var r: Result<SecureString, VaultError>?
s.password(for: e.id, reason: "") { r = $0 }
s.lockNow()   // the Mac sleeps while Touch ID is up
pump { r != nil }
print("unlock that straddled a lock:", r!.map { _ in "ok" }, "isUnlocked:", s.isUnlocked, "(required: false)")
_ = run { s.password(for: e.id, reason: "", completion: $0) }
s.lockAfter = 0.2
pump(until: { false }, 1.0)
print("Lock After lowered from 3600 to 0.2 s, 1 s later isUnlocked:", s.isUnlocked, "(required: false)")
