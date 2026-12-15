import AppKit
_ = NSApplication.shared
import Foundation
import CryptoKit
import AppKit
let dir = FileManager.default.currentDirectoryPath + "/harness/d/out"
try? FileManager.default.removeItem(atPath: dir)
try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
let url = URL(fileURLWithPath: dir + "/v.vault")
let s = mkStore(url, lockAfter: 0.5)
_ = run { s.setUp(completion: $0) }
print("after setUp isUnlocked:", s.isUnlocked, "(lockAfter 0.5s)")
let e = PasswordEntry(host: "a.com", username: "u")
_ = run { s.add(e, secret: PasswordSecret(password: "p"), reason: "t", completion: $0) }
print("after add isUnlocked:", s.isUnlocked)
// Wait 2s of a modal-panel run loop (what NSAlert.runModal / sheets / menu tracking use).
let end = Date().addingTimeInterval(2)
while Date() < end { RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.05)) }
print("2s later, spinning .modalPanel mode: isUnlocked:", s.isUnlocked, " (required: false, Lock After was 0.5s)")
let end2 = Date().addingTimeInterval(2)
while Date() < end2 { RunLoop.main.run(mode: .eventTracking, before: Date().addingTimeInterval(0.05)) }
print("2s later, spinning .eventTracking (menu open) mode: isUnlocked:", s.isUnlocked)
let end3 = Date().addingTimeInterval(1)
while Date() < end3 { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
print("after 1s of .default mode: isUnlocked:", s.isUnlocked)
