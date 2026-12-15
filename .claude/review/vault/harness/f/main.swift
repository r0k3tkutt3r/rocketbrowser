import Foundation
import CryptoKit
let dir = FileManager.default.currentDirectoryPath + "/harness/f/out"
try? FileManager.default.removeItem(atPath: dir)
try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
let url = URL(fileURLWithPath: dir + "/v.vault")
var warnings = 0
NotificationCenter.default.addObserver(forName: .passwordRecoveryDamaged, object: nil, queue: nil) { _ in warnings += 1 }

func edit(_ change: (inout [String: Any]) -> Void) throws {
    var o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    change(&o)
    try JSONSerialization.data(withJSONObject: o).write(to: url)
}
func add(_ host: String) -> String {
    let st = mkStore(url)
    _ = st.isSetUp
    let r = run { st.add(PasswordEntry(host: host, username: "u"), secret: PasswordSecret(password: "p"), reason: "t", completion: $0) }
    if case .success = r { return "ok" } else { return "\(r)" }
}
func hasCheck() throws -> Bool { (try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any])["recoveryCheck"] != nil }

let s = mkStore(url)
guard case .success(let rk) = run({ s.setUp(completion: $0) }) else { fatalError() }
print("setUp writes a check:", try hasCheck())
print("healthy save:", add("a.com"), "warnings:", warnings)

try edit { o in var r = o["recovery"] as! [String: Any]; var d = Data(base64Encoded: r["sealed"] as! String)!; d[5] ^= 0x40; r["sealed"] = d.base64EncodedString(); o["recovery"] = r }
print("save after recovery.sealed byte flip:", add("b.com"), "warnings:", warnings)
try edit { o in var r = o["recovery"] as! [String: Any]; r["iterations"] = -5; o["recovery"] = r }
print("save after iterations = -5:", add("c.com"), "warnings:", warnings)

let fresh = mkStore(url)
_ = fresh.isSetUp
print("restore with the real key on the damaged wrap:", run { fresh.restore(recoveryKey: rk, completion: $0) })

try FileManager.default.removeItem(at: url)
let s2 = mkStore(url)
guard case .success = run({ s2.setUp(completion: $0) }) else { fatalError() }
try edit { o in o.removeValue(forKey: "recoveryCheck") }
let before = warnings
print("older file without a check: save", add("d.com"), "-> check written:", try hasCheck(), "warnings:", warnings - before)

let s3 = mkStore(url)
_ = s3.isSetUp
guard case .success = run({ s3.replaceRecoveryKey(completion: $0) }) else { fatalError() }
print("save after rotation:", add("e.com"), "warnings:", warnings - before)
