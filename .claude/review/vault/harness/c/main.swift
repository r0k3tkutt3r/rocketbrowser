import Foundation
import CryptoKit
let dir = FileManager.default.currentDirectoryPath + "/harness/c/out"
try? FileManager.default.removeItem(atPath: dir)
try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
func mode(_ u: URL) -> String { String(((try? FileManager.default.attributesOfItem(atPath: u.path))?[.posixPermissions] as? Int) ?? -1, radix: 8) }

// 1. recovery key roundtrip
var bad = 0
for _ in 0..<20000 {
    let k = RecoveryKey.generate()
    guard let b = RecoveryKey.normalize(k), RecoveryKey.encode(b) == k else { bad += 1; continue }
}
print("recovery roundtrip failures:", bad)
let k0 = RecoveryKey.generate()
// single typo variants: how many single-char substitutions still decode to the SAME bytes?
let base = RecoveryKey.normalize(k0)!
var same = 0, diff = 0
let chars = Array(k0)
for i in chars.indices where chars[i] != "-" {
    for a in RecoveryKey.alphabet where a != chars[i] {
        var c = chars; c[i] = a
        if let b = RecoveryKey.normalize(String(c)) { if b == base { same += 1 } else { diff += 1 } }
    }
}
print("single-char substitutions decoding to same bytes:", same, " to different (valid-looking) bytes:", diff, "(no checksum: typo is only detected after 1M-round PBKDF2)")
print("ß key forms:", RecoveryKey.normalize("ßß" + String(k0.dropFirst(2)) ) == nil ? "rejected" : "accepted")

// 2. permissions on every write path
let url = URL(fileURLWithPath: dir + "/v.vault")
let s = mkStore(url)
guard case .success(let rk) = run({ s.setUp(completion: $0) }) else { fatalError() }
print("mode after setUp:", mode(url))
let e = PasswordEntry(host: "a.com", url: "https://a.com", username: "u")
_ = run { s.add(e, secret: PasswordSecret(password: "p"), reason: "t", completion: $0) }
print("mode after add:", mode(url))
s.markUsed(id: e.id); print("mode after markUsed:", mode(url))
_ = run { s.replaceRecoveryKey(completion: $0) }; print("mode after rotate:", mode(url))

// 3. date round trip / tamper false positives
var fails = 0
for i in 0..<150 {
    let en = PasswordEntry(host: "h\(i).com", url: "https://h\(i).com/é\u{301}", username: "ü\(i)",
                           title: "t\u{1F600}", created: Date(timeIntervalSinceReferenceDate: Double.random(in: 0...1e9)),
                           modified: Date(timeIntervalSinceReferenceDate: Double.random(in: 0...1e9)))
    let r = run { s.add(en, secret: PasswordSecret(password: "p\(i)"), reason: "t", completion: $0) }
    if case .failure(let err) = r { fails += 1; if fails < 3 { print("add failed:", err) } }
}
print("tamper false positives over 150 adds:", fails, " needsRestore:", s.needsRestore)

// 4. malformed files: no crash on load, and does a save/markUsed ever overwrite an unreadable file?
let good = try Data(contentsOf: url)
var obj = try JSONSerialization.jsonObject(with: good) as! [String: Any]
func tryFile(_ name: String, _ data: Data) {
    try? data.write(to: url)
    let st = mkStore(url)
    let before = try! Data(contentsOf: url)
    _ = st.isSetUp; _ = st.entries(for: "a.com")
    let e2 = st.entriesLoaded.first
    if let e2 { st.markUsed(id: e2.id) }
    let r = run { st.add(PasswordEntry(host: "z.com", username: "z"), secret: PasswordSecret(password: "z"), reason: "t", completion: $0) }
    let after = try! Data(contentsOf: url)
    print("\(name): isSetUp=\(st.isSetUp) needsRestore=\(st.needsRestore) add=\(r.isOk ? "ok" : "fail") fileChanged=\(before != after)")
}
extension Result { var isOk: Bool { if case .success = self { return true }; return false } }
tryFile("empty", Data())
tryFile("garbage", Data("not json".utf8))
tryFile("json-null", Data("null".utf8))
for key in ["gated", "silent", "recovery", "index", "secrets", "indexKeyUnderVaultKey", "version"] {
    var o = obj; o.removeValue(forKey: key)
    tryFile("missing \(key)", try! JSONSerialization.data(withJSONObject: o))
}
var o2 = obj; var gt = o2["gated"] as! [String: Any]; gt["keyBlob"] = Data(repeating: 7, count: 33).base64EncodedString(); o2["gated"] = gt
tryFile("junk gated blob", try! JSONSerialization.data(withJSONObject: o2))
var o3 = obj; var rc = o3["recovery"] as! [String: Any]; rc["iterations"] = -5; o3["recovery"] = rc
tryFile("negative iterations", try! JSONSerialization.data(withJSONObject: o3))
var o4 = obj; var sl = o4["silent"] as! [String: Any]; sl["ephemeralPublicKey"] = Data(repeating: 0, count: 64).base64EncodedString(); o4["silent"] = sl
tryFile("silent bad ephemeral", try! JSONSerialization.data(withJSONObject: o4))
var o5 = obj; o5["version"] = 1
tryFile("version 1 (downgrade label only)", try! JSONSerialization.data(withJSONObject: o5))
print("restore with rk on version-label-only downgrade:")
try? JSONSerialization.data(withJSONObject: o5).write(to: url)
let sr = mkStore(url)
print("  ", run { sr.restore(recoveryKey: rk, completion: $0) })
print("  after: needsRestore=\(sr.needsRestore) mode=\(mode(url))")
