import Foundation
import CryptoKit
let dir = FileManager.default.currentDirectoryPath + "/harness/a/out"
try? FileManager.default.removeItem(atPath: dir)
try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
let url = URL(fileURLWithPath: dir + "/v.vault")
let s = mkStore(url)
guard case .success(let rk) = run({ s.setUp(completion: $0) }) else { fatalError("setup") }
print("recovery key:", rk)
let real = PasswordEntry(host: "bank.com", url: "https://bank.com/", username: "alice")
_ = run { s.add(real, secret: PasswordSecret(password: "HUNTER2"), reason: "t", completion: $0) }

// A v1-shaped backup: same K (rotation never changes K, issue #3), secrets without sealedIndex.
let bytes = RecoveryKey.normalize(rk)!
var f = try JSONDecoder().decode(VaultFile.self, from: Data(contentsOf: url))
let K = try VaultCrypto.openRecovery(f.recovery, recoveryKeyBytes: bytes)
let Ki = SymmetricKey(data: try VaultCrypto.open(f.indexKeyUnderVaultKey, key: K, aad: VaultAAD.indexKey))
var sec = try VaultCrypto.decode(VaultSecrets.self, from: try VaultCrypto.open(f.secrets, key: K, aad: VaultAAD.secrets))
sec.sealedIndex = nil
let forged = VaultIndex(entries: [PasswordEntry(id: real.id, host: "evil.io", url: "https://evil.io/", username: "alice")])
f = VaultFile(version: 1, gated: f.gated, silent: f.silent, recovery: f.recovery,
              indexKeyUnderVaultKey: f.indexKeyUnderVaultKey,
              index: try VaultCrypto.seal(try VaultCrypto.encode(forged), key: Ki, aad: VaultAAD.index),
              secrets: try VaultCrypto.seal(try VaultCrypto.encode(sec), key: K, aad: VaultAAD.secrets),
              modified: Date())
try JSONEncoder().encode(f).write(to: url)
print("planted v1-shaped file with forged index (bank.com entry -> evil.io)")

let s2 = mkStore(url)
print("fresh load isSetUp:", s2.isSetUp, " needsRestore:", s2.needsRestore)
let r = run { s2.restore(recoveryKey: rk, completion: $0) }
print("restore with the user's real recovery key:", r)
print("entries(for: evil.io):", s2.entries(for: "evil.io").map { $0.host + " " + $0.username })
print("entries(for: bank.com):", s2.entries(for: "bank.com").map { $0.host })
if let e = s2.entries(for: "evil.io").first {
    let p = run { s2.password(for: e.id, reason: "fill", completion: $0) }
    if case .success(let sp) = p { sp.withString { print("password released for the evil.io entry:", $0) } } else { print("password:", p) }
}
let s3 = mkStore(url)
let ok = run { s3.withSecrets(reason: "x", { $0.sealedIndex?.entries.map { $0.host } ?? [] }, completion: $0) }
print("sealedIndex hosts after restore (now stamped authentic):", ok)
