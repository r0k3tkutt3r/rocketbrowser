import Foundation
import CryptoKit
let dir = FileManager.default.currentDirectoryPath + "/harness/h/out"
try? FileManager.default.removeItem(atPath: dir)
try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
let url = URL(fileURLWithPath: dir + "/v.vault")
let s = mkStore(url)
guard case .success(let oldKey) = run({ s.setUp(completion: $0) }) else { fatalError() }
let pre = PasswordEntry(host: "pre.example", username: "u")
_ = run { s.add(pre, secret: PasswordSecret(password: "pre"), reason: "", completion: $0) }
let backup = try Data(contentsOf: url)
guard case .success(let newKey) = run({ s.replaceRecoveryKey(completion: $0) }) else { fatalError() }
let after = PasswordEntry(host: "after.example", username: "u")
print("save after rotation:", run { s.add(after, secret: PasswordSecret(password: "SAVED-AFTER-ROTATION"), reason: "", completion: $0) })

let old = try VaultCrypto.decode(VaultFile.self, from: backup)
let kOld = try VaultCrypto.openRecovery(old.recovery, recoveryKeyBytes: RecoveryKey.normalize(oldKey)!)
let today = try VaultCrypto.decode(VaultFile.self, from: Data(contentsOf: url))
let attack = Result { try VaultCrypto.decode(VaultSecrets.self, from: VaultCrypto.open(today.secrets, key: kOld, aad: VaultAAD.secrets)).byID.values.map(\.password) }
print("pre-rotation backup + old key opens today's secrets:", attack.map { $0.sorted() }, "(required: failure)")

let fresh = mkStore(url)
print("fresh instance reads both passwords:", run { fresh.password(for: pre.id, reason: "", completion: $0) }.map { $0.withString { $0 } },
      run { fresh.password(for: after.id, reason: "", completion: $0) }.map { $0.withString { $0 } })
print("fresh instance lists:", fresh.entriesLoaded.map(\.host).sorted())
let r = mkStore(url); _ = r.isSetUp
print("new recovery key restores today's file:", run { r.restore(recoveryKey: newKey, completion: $0) })
