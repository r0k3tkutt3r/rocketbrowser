import Foundation
import CryptoKit
import LocalAuthentication

struct SoftEnclave: EnclaveProvider {
    var isAvailable: Bool { true }
    func makeKey(gated: Bool) throws -> Data {
        Data([gated ? 1 : 0]) + P256.KeyAgreement.PrivateKey().rawRepresentation
    }
    private func priv(_ blob: Data) throws -> P256.KeyAgreement.PrivateKey {
        guard blob.count == 33 else { throw VaultError.enclaveKeyUnusable }
        return try P256.KeyAgreement.PrivateKey(rawRepresentation: blob.dropFirst())
    }
    func publicKey(for blob: Data) throws -> Data { try priv(blob).publicKey.rawRepresentation }
    func sharedSecret(blob: Data, ephemeralPublic: Data, context: LAContext?) throws -> SharedSecret {
        if blob.first == 1 && context == nil { throw VaultError.authenticationRequired }
        let peer: P256.KeyAgreement.PublicKey
        do { peer = try P256.KeyAgreement.PublicKey(rawRepresentation: ephemeralPublic) } catch { throw VaultError.corrupt }
        return try priv(blob).sharedSecretFromKeyAgreement(with: peer)
    }
    func usableWithoutPresence(blob: Data) -> Bool { blob.first == 0 }
}
final class StubAuth: Authenticator {
    func authenticate(reason: String, completion: @escaping (Result<LAContext?, VaultError>) -> Void) {
        DispatchQueue.main.async { completion(.success(LAContext())) }
    }
}
func pump(until: @escaping () -> Bool, _ secs: Double = 30) {
    let end = Date().addingTimeInterval(secs)
    while !until() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
}
func run<T>(_ f: (@escaping (Result<T, VaultError>) -> Void) -> Void) -> Result<T, VaultError> {
    var r: Result<T, VaultError>?
    f { r = $0 }
    pump { r != nil }
    return r ?? .failure(.cancelled)
}
func mkStore(_ url: URL, lockAfter: TimeInterval = 0) -> PasswordStore {
    let s = PasswordStore(fileURL: url, enclave: SoftEnclave(), authenticator: StubAuth(), lockAfter: lockAfter)
    s.recoveryIterations = 100_000
    return s
}
