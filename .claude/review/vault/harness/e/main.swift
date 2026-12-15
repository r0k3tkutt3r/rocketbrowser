import Foundation
import CryptoKit
let dir = FileManager.default.currentDirectoryPath + "/harness/e/out"
try? FileManager.default.removeItem(atPath: dir)
try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
let url = URL(fileURLWithPath: dir + "/v.vault")
let s = mkStore(url)
guard case .success(let rk) = run({ s.setUp(completion: $0) }) else { fatalError() }
let e = PasswordEntry(host: "a.com", username: "u")
_ = run { s.add(e, secret: PasswordSecret(password: "p"), reason: "t", completion: $0) }
let good = try Data(contentsOf: url)
let obj = try JSONSerialization.jsonObject(with: good) as! [String: Any]
var rng = SystemRandomNumberGenerator()
var counts: [String: Int] = [:]
let fields: [(String, String)] = [("gated","keyBlob"),("gated","ephemeralPublicKey"),("gated","sealed"),("silent","keyBlob"),("silent","ephemeralPublicKey"),("silent","sealed"),("recovery","salt"),("recovery","sealed")]
for i in 0..<400 {
    var o = obj
    let (outer, inner) = fields[i % fields.count]
    var sub = o[outer] as! [String: Any]
    var d = Data(base64Encoded: sub[inner] as! String)!
    switch i % 3 {
    case 0: d[Int.random(in: 0..<d.count)] ^= UInt8.random(in: 1...255)
    case 1: d = d.prefix(Int.random(in: 0..<d.count))
    default: d = Data((0..<Int.random(in: 0...80)).map { _ in UInt8.random(in: 0...255) })
    }
    sub[inner] = d.base64EncodedString(); o[outer] = sub
    try JSONSerialization.data(withJSONObject: o).write(to: url)
    let st = mkStore(url)
    _ = st.isSetUp
    let r = run { st.add(PasswordEntry(host: "z.com", username: "z"), secret: PasswordSecret(password: "z"), reason: "t", completion: $0) }
    let key = "\(outer).\(inner) -> setUp=\(st.isSetUp) add=\({ if case .success = r { return "ok" } else { return "fail" } }())"
    counts[key, default: 0] += 1
}
for (k, v) in counts.sorted(by: { $0.key < $1.key }) { print(v, k) }
print("no crash in 400 mutated loads")
// and: restore after each kind of damage to recovery wrap
try good.write(to: url)
let st = mkStore(url)
print("control restore with right key on good file:", run { st.restore(recoveryKey: rk, completion: $0) })
