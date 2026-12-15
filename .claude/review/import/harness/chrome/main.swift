import CommonCrypto
import Foundation
import SQLite3

// Synthetic Chrome profile only. Never touches the real Chrome directory or keychain.
// Usage:
//   t key                         print the derived key for the fixed test password
//   t make <root>                 write <root>/Default/Login Data with fake rows
//   t make-corrupt <root>         same, then corrupt bytes in the middle of the file
//   t garbage <root>             write a non-SQLite file as Login Data
//   t read <root>                 read via ChromeImport.read(profiles:in:key:)
//   t empty-password              deriveKey with an empty password (crash probe)
let args = CommandLine.arguments
let testPassword = "test-password"
let key = ChromeImport.deriveKey(safeStoragePassword: testPassword)

func encrypt(_ plain: String, prefix: String = "v10") -> Data {
    let body = Array(plain.utf8)
    var out = [UInt8](repeating: 0, count: body.count + 32)
    var moved = 0
    let iv = [UInt8](repeating: 0x20, count: 16)
    let status = key.withUnsafeBytes { k in
        body.withUnsafeBytes { b in
            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                    k.baseAddress, key.count, iv, b.baseAddress, body.count, &out, out.count, &moved)
        }
    }
    precondition(status == kCCSuccess)
    return Data(prefix.utf8) + Data(out.prefix(moved))
}

func makeDB(at dir: URL, rows: Int) {
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("Login Data").path
    try? FileManager.default.removeItem(atPath: file)
    var db: OpaquePointer?
    precondition(sqlite3_open(file, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    sqlite3_exec(db, "CREATE TABLE logins (origin_url TEXT, action_url TEXT, username_value TEXT, password_value BLOB, blacklisted_by_user INTEGER)", nil, nil, nil)
    var stmt: OpaquePointer?
    sqlite3_prepare_v2(db, "INSERT INTO logins VALUES (?,?,?,?,?)", -1, &stmt, nil)
    defer { sqlite3_finalize(stmt) }
    func insert(_ origin: String, _ user: String, _ blob: Data, _ blacklisted: Int32) {
        sqlite3_reset(stmt)
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, origin, -1, transient)
        sqlite3_bind_text(stmt, 2, origin, -1, transient)
        sqlite3_bind_text(stmt, 3, user, -1, transient)
        _ = blob.withUnsafeBytes { sqlite3_bind_blob(stmt, 4, $0.baseAddress, Int32(blob.count), nil) }
        sqlite3_bind_int(stmt, 5, blacklisted)
        sqlite3_step(stmt)
    }
    insert("https://good.example/", "alice", encrypt("pw-alice"), 0)
    insert("https://v11.example/", "bob", encrypt("pw-bob", prefix: "v11"), 0)
    insert("https://never.example/", "", Data(), 1)
    insert("https://bad.example/", "carol", Data([1, 2, 3, 4]), 0)
    for i in 0..<rows {
        insert("https://site\(i).example/", "user\(i)", encrypt("secret-\(i)-" + String(repeating: "x", count: 200)), 0)
    }
}

func tempDirs() -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
        .filter { $0.hasPrefix("rocket-chrome-") }
}

switch args.count > 1 ? args[1] : "" {
case "key":
    print("key hex: \(key.map { String(format: "%02x", $0) }.joined())")

case "make":
    makeDB(at: URL(fileURLWithPath: args[2]).appendingPathComponent("Default"), rows: 0)
    print("wrote small DB")

case "make-corrupt":
    let dir = URL(fileURLWithPath: args[2]).appendingPathComponent("Default")
    makeDB(at: dir, rows: 400)
    let file = dir.appendingPathComponent("Login Data")
    var bytes = [UInt8](try! Data(contentsOf: file))
    // Damage a page that is not the first (the schema page) so the table still parses.
    let start = 4096 * 2, end = min(bytes.count, 4096 * 3)
    for i in start..<end { bytes[i] = 0xFF }
    try! Data(bytes).write(to: file)
    print("corrupted bytes \(start)..<\(end) of \(bytes.count)")

case "garbage":
    let dir = URL(fileURLWithPath: args[2]).appendingPathComponent("Default")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try! Data("this is not a database".utf8).write(to: dir.appendingPathComponent("Login Data"))
    print("wrote garbage")

case "read":
    let root = URL(fileURLWithPath: args[2])
    let profiles = ChromeImport.profiles(in: root)
    let before = Set(tempDirs())
    do {
        let result = try ChromeImport.read(profiles: profiles, in: root, key: key)
        print("ok: \(result.credentials.count) credentials, unreadable \(result.unreadableRows)")
        for c in result.credentials { print("  \(c.host) \(c.username) \(c.password)") }
    } catch {
        print("threw: \(error)")
    }
    let leftover = Set(tempDirs()).subtracting(before)
    print("rocket-chrome temp dirs left behind: \(leftover.count)")

case "decrypt-probe":
    let samples: [(String, Data)] = [
        ("v10 empty body", Data("v10".utf8)),
        ("v10 short body", Data("v10".utf8) + Data(repeating: 0, count: 5)),
        ("v10 bad padding", Data("v10".utf8) + Data(repeating: 0x41, count: 16)),
        ("v20 valid ciphertext", encrypt("x", prefix: "v20")),
        ("plain ascii", Data("hunter2".utf8)),
    ]
    for (name, blob) in samples {
        print("\(name): \(String(describing: ChromeImport.decrypt(blob, key: key)))")
    }

case "empty-password":
    let k = ChromeImport.deriveKey(safeStoragePassword: "")
    print("empty password key bytes: \(k.count)")

default:
    print("usage: see source")
}
