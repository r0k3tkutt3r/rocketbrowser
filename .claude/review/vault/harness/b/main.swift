import Foundation
import CryptoKit
import LocalAuthentication
let p = SecureEnclaveProvider()
print("SE available:", p.isAvailable)
guard p.isAvailable else { exit(0) }
let g = try p.makeKey(gated: true)
print("gated key made, blob bytes:", g.count)
print("gatedPeer valid point:", (try? P256.KeyAgreement.PublicKey(rawRepresentation: VaultCrypto.gatedPeer)) != nil)
print("usableWithoutPresence(real gated key):", p.usableWithoutPresence(blob: g))
let s = try p.makeKey(gated: false)
print("usableWithoutPresence(silent key):", p.usableWithoutPresence(blob: s))
for n in [0, 1, 16, 33, 200, 500] {
    let junk = Data((0..<n).map { _ in UInt8.random(in: 0...255) })
    _ = p.usableWithoutPresence(blob: junk)
    _ = try? p.publicKey(for: junk)
}
var mutated = g; mutated[mutated.count/2] ^= 0xff
print("mutated gated blob usableWithoutPresence:", p.usableWithoutPresence(blob: mutated))
print("no crash on junk blobs")
