import Foundation
import CryptoKit
let dir = FileManager.default.currentDirectoryPath + "/harness/g/out"
try? FileManager.default.removeItem(atPath: dir)
try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
func fresh(_ name: String) -> URL { URL(fileURLWithPath: dir + "/\(name).vault") }
func hostsOnDisk(_ url: URL) -> [String] {
    let s = mkStore(url); return s.entriesLoaded.map(\.host).sorted()
}
func both<A, B>(_ a: (@escaping (Result<A, VaultError>) -> Void) -> Void,
                _ b: (@escaping (Result<B, VaultError>) -> Void) -> Void) -> (Result<A, VaultError>?, Result<B, VaultError>?) {
    var ra: Result<A, VaultError>?, rb: Result<B, VaultError>?
    a { ra = $0 }; b { rb = $0 }
    pump { ra != nil && rb != nil }
    return (ra, rb)
}

// T2: two saves issued together, key cached (Lock After > 0).
do {
    let url = fresh("t2"); let s = mkStore(url, lockAfter: 600)
    _ = run { s.setUp(completion: $0) }
    let (a, b) = both({ s.add(PasswordEntry(host: "a.example", username: "u"), secret: PasswordSecret(password: "1"), reason: "", completion: $0) },
                      { s.add(PasswordEntry(host: "b.example", username: "u"), secret: PasswordSecret(password: "2"), reason: "", completion: $0) })
    print("T2 completions:", a!, b!, "| hosts on disk:", hostsOnDisk(url), "(required: both)")
}
// T1: rotation overlapping a save.
do {
    let url = fresh("t1"); let s = mkStore(url, lockAfter: 600)
    guard case .success(let oldKey) = run({ s.setUp(completion: $0) }) else { fatalError() }
    let (rot, add) = both({ s.replaceRecoveryKey(completion: $0) },
                          { s.add(PasswordEntry(host: "c.example", username: "u"), secret: PasswordSecret(password: "3"), reason: "", completion: $0) })
    guard case .success(let newKey) = rot! else { fatalError("\(rot!)") }
    print("T1 add:", add!, "| hosts:", hostsOnDisk(url))
    let r1 = mkStore(url); _ = r1.isSetUp
    print("T1 new key opens vault:", run { r1.restore(recoveryKey: newKey, completion: $0) }, "(required: success)")
    let r2 = mkStore(url); _ = r2.isSetUp
    print("T1 old key opens vault:", run { r2.restore(recoveryKey: oldKey, completion: $0) }, "(required: failure)")
}
// T4: two setups pending at once in one instance.
do {
    let url = fresh("t4"); let s = mkStore(url, lockAfter: 600)
    let (a, b) = both({ s.setUp(completion: $0) }, { s.setUp(completion: $0) })
    print("T4 setUp A:", a!.map { _ in "key" }, "B:", b!.map { _ in "key" }, "(required: exactly one success)")
    _ = run { s.add(PasswordEntry(host: "d.example", username: "u"), secret: PasswordSecret(password: "4"), reason: "", completion: $0) }
    print("T4 hosts after:", hostsOnDisk(url))
}
// T4b: two instances each set up.
do {
    let url = fresh("t4b"); let a = mkStore(url); let b = mkStore(url)
    _ = a.isSetUp; _ = b.isSetUp
    let ra = run { a.setUp(completion: $0) }; let rb = run { b.setUp(completion: $0) }
    print("T4b instance A:", ra.map { _ in "key" }, "B:", rb.map { _ in "key" }, "(required: B refused)")
}
// T3: two instances, each with a loaded copy, both save.
do {
    let url = fresh("t3"); let a = mkStore(url, lockAfter: 600)
    _ = run { a.setUp(completion: $0) }
    let b = mkStore(url, lockAfter: 600); _ = b.isSetUp
    print("T3 A add:", run { a.add(PasswordEntry(host: "a.example", username: "u"), secret: PasswordSecret(password: "1"), reason: "", completion: $0) })
    let rb = run { b.add(PasswordEntry(host: "b.example", username: "u"), secret: PasswordSecret(password: "2"), reason: "", completion: $0) }
    print("T3 B add on stale copy:", rb, "(required: refused, not written over)")
    print("T3 B retry:", run { b.add(PasswordEntry(host: "b.example", username: "u"), secret: PasswordSecret(password: "2"), reason: "", completion: $0) })
    print("T3 hosts on disk:", hostsOnDisk(url), "(required: both)")
}
