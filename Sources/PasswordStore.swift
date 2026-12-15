import Foundation
import CryptoKit
import LocalAuthentication

extension Notification.Name {
    static let passwordsDidChange = Notification.Name("rocket.passwordsDidChange")
    /// Posted whenever the vault key is dropped. Anything showing decrypted text has to
    /// clear it: wiping the key achieves nothing while the password is still on screen.
    static let passwordsDidLock = Notification.Name("rocket.passwordsDidLock")
    /// The recovery wrap no longer matches what Rocket sealed: the key on paper may
    /// not open this vault any more, and a new one should be made while K still opens.
    static let passwordRecoveryDamaged = Notification.Name("rocket.passwordRecoveryDamaged")
}

// MARK: - Authentication

/// Hands back an `LAContext` that has just passed device-owner authentication (Touch
/// ID, with the macOS password as the system's own fallback). Always completes on the
/// main thread. Harnesses substitute a stub that returns a bare `LAContext()`.
protocol Authenticator {
    func authenticate(reason: String, completion: @escaping (Result<LAContext?, VaultError>) -> Void)
}

final class LocalAuthenticator: Authenticator {
    func authenticate(reason: String, completion: @escaping (Result<LAContext?, VaultError>) -> Void) {
        let context = LAContext()
        // Every operation is its own decision: no reuse of a recent Touch ID.
        context.touchIDAuthenticationAllowableReuseDuration = 0
        // If the enclave decides it wants its own authentication anyway (this context
        // is handed straight to it afterwards), it prompts with this wording rather
        // than a bare default.
        context.localizedReason = reason
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            completion(.failure(.authenticationFailed(error)))
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, evaluationError in
            DispatchQueue.main.async {
                if ok {
                    completion(.success(context))
                } else if let la = evaluationError as? LAError,
                          [.userCancel, .appCancel, .systemCancel].contains(la.code) {
                    completion(.failure(.cancelled))
                } else {
                    completion(.failure(.authenticationFailed(evaluationError)))
                }
            }
        }
    }
}

// MARK: - Store

/// Owns the vault. The index (sites and usernames) is decrypted once, silently, and
/// kept; secrets exist only inside `mutate`/`withSecrets`, behind one authentication
/// per operation unless `lockAfter` says the key may be kept for a while.
///
/// Every enclave call and every PBKDF2 derivation runs on `queue`, never on the main
/// thread: the enclave may put up its own authentication dialog, and a million rounds
/// of PBKDF2 take long enough to drop frames. State (`file`, `entries`, `indexKey`,
/// `cachedKey`) is read and written on the main thread only; the queue is handed
/// immutable copies and hands results back.
final class PasswordStore {

    static let shared = PasswordStore()

    static var defaultFileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Rocket", isDirectory: true)
            .appendingPathComponent("passwords.vault")
    }

    static var storedLockAfter: TimeInterval {
        TimeInterval(UserDefaults.standard.object(forKey: "PasswordsLockAfter") as? Int ?? 0)
    }

    let fileURL: URL
    private let enclave: EnclaveProvider
    private let authenticator: Authenticator
    private let queue = DispatchQueue(label: "com.kushmodi.rocket.passwords", qos: .userInitiated)

    /// Seconds an unlocked vault key stays cached; 0 means every operation authenticates.
    var lockAfter: TimeInterval {
        // A shorter setting applies to a key already cached, not just the next one.
        didSet { if lockAfter <= 0 { lockNow() } else if cachedKey != nil { touchLockTimer() } }
    }
    /// PBKDF2 work factor for the recovery wrap. Harnesses lower it.
    var recoveryIterations = VaultCrypto.recoveryIterations

    private var file: VaultFile?
    private var indexKey: SymmetricKey?
    private var index = VaultIndex()
    var entries: [PasswordEntry] { index.entries }
    /// passwords.vault exists but this Mac's enclave cannot open its silent key: the
    /// one check that needs no prompt, and a blob from another enclave always fails it.
    private(set) var needsRestore = false
    private var loaded = false

    private var cachedKey: SecureBytes?
    private var lockTimer: Timer?
    private var lockGeneration = 0

    /// SHA-256 of the bytes this instance last read or wrote; nil when it knows of no
    /// file. Every write checks the disk still holds exactly this, so a second Rocket
    /// (or a setup racing a vault that just appeared) is refused instead of written over.
    private var diskDigest: Data?
    private var operationRunning = false
    private var pendingOperations: [() -> Void] = []

    init(fileURL: URL = PasswordStore.defaultFileURL,
         enclave: EnclaveProvider = SecureEnclaveProvider(),
         authenticator: Authenticator = LocalAuthenticator(),
         lockAfter: TimeInterval = PasswordStore.storedLockAfter) {
        self.fileURL = fileURL
        self.enclave = enclave
        self.authenticator = authenticator
        self.lockAfter = lockAfter
    }

    // MARK: State

    var isEnclaveAvailable: Bool { enclave.isAvailable }
    var fileExists: Bool { FileManager.default.fileExists(atPath: fileURL.path) }
    var isSetUp: Bool { load(); return file != nil && !needsRestore }
    var isUnlocked: Bool { cachedKey != nil }

    var entriesLoaded: [PasswordEntry] { load(); return entries }

    func entries(for host: String) -> [PasswordEntry] {
        load()
        return SiteMatcher.rank(entries: entries, forPageHost: host)
    }

    func entry(id: UUID) -> PasswordEntry? {
        load()
        return entries.first { $0.id == id }
    }

    var passkeysLoaded: [PasskeyEntry] { load(); return index.passkeys }

    /// Passkeys whose relying party id this host may use, most recently used first.
    func passkeys(forRPID rpID: String) -> [PasskeyEntry] {
        load()
        return index.passkeys.filter { $0.rpID == rpID }
            .sorted { ($0.lastUsed ?? $0.created) > ($1.lastUsed ?? $1.created) }
    }

    /// Opens the index with the silent enclave key. Synchronous on purpose: it never
    /// prompts, it happens once, and the menus and dropdown ask for `entries` inline.
    ///
    /// A vault that is present but unreadable must NOT look like a fresh install. It
    /// reports `needsRestore` instead, because the alternative — falling through to
    /// "set up Rocket Passwords" — would let the next save overwrite a real vault with
    /// an empty one and destroy every password in it.
    private func load() {
        guard !loaded else { return }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            // Nothing to read yet. Deliberately not latched: another Rocket instance
            // may create the vault while this one is running.
            return
        }
        loaded = true
        let data = try? Data(contentsOf: fileURL)
        diskDigest = data.map(Self.digest)
        guard let data, let decoded = try? VaultCrypto.decode(VaultFile.self, from: data) else {
            needsRestore = true
            return
        }
        file = decoded
        guard decoded.version == VaultFile.currentVersion,
              !enclave.usableWithoutPresence(blob: decoded.gated.keyBlob) else {
            needsRestore = true
            return
        }
        do {
            let key = try VaultCrypto.unwrap(decoded.silent, enclave: enclave, context: nil, aad: VaultAAD.silent)
            let indexData = try VaultCrypto.open(decoded.index, key: key, aad: VaultAAD.index)
            index = try VaultCrypto.decode(VaultIndex.self, from: indexData)
            indexKey = key
        } catch {
            needsRestore = true
        }
    }

    // MARK: Setup

    /// Creates the vault and returns the recovery key, which is shown exactly once.
    /// The gated wrap is made and opened (one authentication) before anything is
    /// written: a vault that could never be unlocked must not be saved.
    func setUp(completion: @escaping (Result<String, VaultError>) -> Void) {
        exclusively(completion) { done in self.performSetUp(completion: done) }
    }

    private func performSetUp(completion: @escaping (Result<String, VaultError>) -> Void) {
        load()
        let generation = lockGeneration
        guard enclave.isAvailable else { completion(.failure(.enclaveUnavailable)); return }
        // Creating a vault must never be able to replace one. The file check is the
        // load-bearing half: an in-memory `file == nil` can also mean "this instance
        // failed to read it", and writing over the real vault destroys it beyond any
        // recovery key.
        guard file == nil, !fileExists else { completion(.failure(.corrupt)); return }
        let vaultKey = SymmetricKey(size: .bits256)
        let newIndexKey = SymmetricKey(size: .bits256)
        let recoveryKey = RecoveryKey.generate()
        let iterations = recoveryIterations

        // Key creation and the recovery derivation both belong off the main thread.
        onQueue({
            try self.makeFile(vaultKey: vaultKey, indexKey: newIndexKey,
                              recoveryKeyBytes: RecoveryKey.normalize(recoveryKey)!,
                              index: VaultIndex(), secrets: VaultSecrets(), iterations: iterations)
        }, then: { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let draft):
                self.authenticator.authenticate(reason: "set up Rocket Passwords") { authResult in
                    switch authResult {
                    case .failure(let error):
                        completion(.failure(error))
                    case .success(let context):
                        // The enclave round trip stays on the queue (it can raise its
                        // own dialog); the write happens on main, where every other
                        // write to this file happens.
                        self.onQueue({
                            try self.sealingGatedWrap(of: draft, vaultKey: vaultKey, context: context)
                        }, then: { writeResult in
                            switch writeResult {
                            case .failure(let error):
                                completion(.failure(error))
                            case .success(let sealed):
                                do {
                                    try self.write(sealed, replacing: nil)
                                } catch {
                                    completion(.failure(Self.wrap(error)))
                                    return
                                }
                                self.file = sealed
                                self.indexKey = newIndexKey
                                self.index = VaultIndex()
                                self.needsRestore = false
                                self.cache(vaultKey, unlockedSince: generation)
                                NotificationCenter.default.post(name: .passwordsDidChange, object: self)
                                completion(.success(recoveryKey))
                            }
                        })
                    }
                }
            }
        })
    }

    private func makeFile(vaultKey: SymmetricKey, indexKey: SymmetricKey, recoveryKeyBytes: [UInt8],
                          index: VaultIndex, secrets: VaultSecrets, iterations: Int,
                          keeping existingRecovery: RecoveryWrap? = nil) throws -> VaultFile {
        let gatedBlob = try enclave.makeKey(gated: true)
        let silentBlob = try enclave.makeKey(gated: false)
        var secrets = secrets
        secrets.sealedIndex = index.withoutUsage
        let recovery = try existingRecovery
            ?? VaultCrypto.sealRecovery(vaultKey, recoveryKeyBytes: recoveryKeyBytes, iterations: iterations)
        return VaultFile(
            version: VaultFile.currentVersion,
            // Empty until `sealingGatedWrap`: making it takes an authenticated context.
            gated: EnclaveWrap(keyBlob: gatedBlob, ephemeralPublicKey: VaultCrypto.gatedPeer, sealed: Data()),
            silent: try VaultCrypto.wrap(indexKey, blob: silentBlob, enclave: enclave, aad: VaultAAD.silent),
            recovery: recovery,
            indexKeyUnderVaultKey: try VaultCrypto.seal(indexKey.withUnsafeBytes { Data($0) },
                                                        key: vaultKey, aad: VaultAAD.indexKey),
            index: try VaultCrypto.seal(try VaultCrypto.encode(index), key: indexKey, aad: VaultAAD.index),
            secrets: try VaultCrypto.seal(try VaultCrypto.encode(secrets), key: vaultKey, aad: VaultAAD.secrets),
            modified: Date(),
            recoveryCheck: try VaultCrypto.sealRecoveryCheck(for: recovery, key: vaultKey))
    }

    private func sealingGatedWrap(of draft: VaultFile, vaultKey: SymmetricKey, context: LAContext?) throws -> VaultFile {
        var sealed = draft
        sealed.gated = try VaultCrypto.wrapGated(vaultKey, blob: draft.gated.keyBlob,
                                                 enclave: enclave, context: context)
        guard try VaultCrypto.unwrapGated(sealed.gated, enclave: enclave, context: context) == vaultKey else {
            throw VaultError.corrupt
        }
        return sealed
    }

    /// Runs `work` on the crypto queue and delivers its result on the main thread.
    private func onQueue<T>(_ work: @escaping () throws -> T,
                            then completion: @escaping (Result<T, VaultError>) -> Void) {
        queue.async {
            let result: Result<T, VaultError>
            do { result = .success(try work()) } catch { result = .failure(Self.wrap(error)) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    // MARK: Unlocking

    private func obtainVaultKey(reason: String, completion: @escaping (Result<SymmetricKey, VaultError>) -> Void) {
        load()
        guard let file, !needsRestore else {
            completion(.failure(needsRestore ? .enclaveKeyUnusable : .notSetUp))
            return
        }
        if let cachedKey {
            touchLockTimer()
            completion(.success(cachedKey.symmetricKey))
            return
        }
        let generation = lockGeneration
        authenticator.authenticate(reason: reason) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let context):
                self.onQueue({
                    do {
                        return try VaultCrypto.unwrapGated(file.gated, enclave: self.enclave, context: context)
                    } catch VaultError.corrupt {
                        // Authenticated, and the wrap still would not open: it was not
                        // made by this key.
                        throw VaultError.tampered
                    }
                }, then: { unwrapped in
                    if case .success(let key) = unwrapped { self.cache(key, unlockedSince: generation) }
                    if case .failure(.tampered) = unwrapped { self.requireRestore() }
                    completion(unwrapped)
                })
            }
        }
    }

    private func requireRestore() {
        needsRestore = true
        NotificationCenter.default.post(name: .passwordsDidChange, object: self)
    }

    /// `since` is `lockGeneration` from before the authentication that produced `key`.
    /// A lock in between (sleep, screen lock, Lock Now) means this unlock belongs to a
    /// session that has ended: the operation may finish, but the key is not kept.
    private func cache(_ key: SymmetricKey, unlockedSince generation: Int) {
        guard lockAfter > 0, generation == lockGeneration else { return }
        cachedKey?.wipe()
        cachedKey = SecureBytes(key)
        touchLockTimer()
    }

    private func touchLockTimer() {
        lockTimer?.invalidate()
        lockTimer = nil
        guard lockAfter > 0 else { return }
        // Common modes, not the default: a timer in the default mode does not fire while
        // a menu is open or a modal sheet is up, and the key stayed cached past its time.
        let timer = Timer(timeInterval: lockAfter, repeats: false) { [weak self] _ in
            self?.lockNow()
        }
        RunLoop.main.add(timer, forMode: .common)
        lockTimer = timer
    }

    func lockNow() {
        lockGeneration += 1
        lockTimer?.invalidate()
        lockTimer = nil
        cachedKey?.wipe()
        cachedKey = nil
        NotificationCenter.default.post(name: .passwordsDidLock, object: self)
    }

    // MARK: Secrets

    /// The only path to K. Runs `body` with the decrypted secrets and a working copy of
    /// the index; whatever it changes is re-sealed and saved before `completion`.
    /// `body` runs off the main thread, so it must stay pure data work — no UI.
    func mutate<T>(reason: String,
                   _ body: @escaping (inout VaultIndex, inout VaultSecrets) throws -> T,
                   completion: @escaping (Result<T, VaultError>) -> Void) {
        exclusively(completion) { done in self.performMutate(reason: reason, body, completion: done) }
    }

    private func performMutate<T>(reason: String,
                                  _ body: @escaping (inout VaultIndex, inout VaultSecrets) throws -> T,
                                  completion: @escaping (Result<T, VaultError>) -> Void) {
        obtainVaultKey(reason: reason) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let key):
                guard let file = self.file, let indexKey = self.indexKey else {
                    completion(.failure(.notSetUp))
                    return
                }
                let currentIndex = self.index
                self.onQueue({ () -> (T, VaultFile?, VaultIndex, recoveryDamaged: Bool) in
                    // A check that fails is left as it is, never re-sealed over: blessing
                    // the damaged wrap would hide the one thing worth telling the user.
                    let recoveryDamaged = file.recoveryCheck.map {
                        !VaultCrypto.recoveryCheckMatches($0, wrap: file.recovery, key: key)
                    } ?? false
                    var secretsData = try VaultCrypto.open(file.secrets, key: key, aad: VaultAAD.secrets)
                    defer { secretsData.resetBytes(in: 0..<secretsData.count) }
                    var secrets = try VaultCrypto.decode(VaultSecrets.self, from: secretsData)
                    guard secrets.sealedIndex == currentIndex.withoutUsage else { throw VaultError.tampered }
                    var index = currentIndex
                    let value = try body(&index, &secrets)
                    secrets.sealedIndex = index.withoutUsage
                    var newSecrets = try VaultCrypto.encode(secrets)
                    defer { newSecrets.resetBytes(in: 0..<newSecrets.count) }
                    let newIndex = try VaultCrypto.encode(index)
                    let oldIndex = try VaultCrypto.encode(currentIndex)
                    guard newSecrets != secretsData || newIndex != oldIndex || file.recoveryCheck == nil else {
                        return (value, nil, currentIndex, recoveryDamaged)
                    }
                    var updated = file
                    if file.recoveryCheck == nil {
                        updated.recoveryCheck = try VaultCrypto.sealRecoveryCheck(for: file.recovery, key: key)
                    }
                    updated.secrets = try VaultCrypto.seal(newSecrets, key: key, aad: VaultAAD.secrets)
                    updated.index = try VaultCrypto.seal(newIndex, key: indexKey, aad: VaultAAD.index)
                    updated.modified = Date()
                    return (value, updated, index, recoveryDamaged)
                }, then: { outcome in
                    switch outcome {
                    case .failure(let error):
                        if case .tampered = error { self.requireRestore() }
                        completion(.failure(error))
                    case .success(let (value, updatedFile, updatedIndex, recoveryDamaged)):
                        if recoveryDamaged {
                            NotificationCenter.default.post(name: .passwordRecoveryDamaged, object: self)
                        }
                        guard let updatedFile else { completion(.success(value)); return }
                        // Written here rather than on the crypto queue so that the main
                        // thread is the single point that touches `file`, `entries` and
                        // the file itself. Writing from the queue raced `markUsed`,
                        // whose synchronous main-thread write could land last and
                        // silently revert an edit — or a recovery-key rotation the user
                        // had already been shown and told was irreversible.
                        do {
                            try self.write(updatedFile)
                        } catch {
                            completion(.failure(Self.wrap(error)))
                            return
                        }
                        self.file = updatedFile
                        self.index = updatedIndex
                        NotificationCenter.default.post(name: .passwordsDidChange, object: self)
                        completion(.success(value))
                    }
                })
            }
        }
    }

    func withSecrets<T>(reason: String,
                        _ body: @escaping (VaultSecrets) throws -> T,
                        completion: @escaping (Result<T, VaultError>) -> Void) {
        mutate(reason: reason, { _, secrets in try body(secrets) }, completion: completion)
    }

    func password(for id: UUID, reason: String,
                  completion: @escaping (Result<SecureString, VaultError>) -> Void) {
        withSecrets(reason: reason, { secrets in
            guard let secret = secrets[id] else { throw VaultError.corrupt }
            return SecureString(secret.password)
        }, completion: completion)
    }

    func add(_ entry: PasswordEntry, secret: PasswordSecret, reason: String,
             completion: @escaping (Result<Void, VaultError>) -> Void) {
        mutate(reason: reason, { index, secrets in
            index.entries.append(entry)
            secrets[entry.id] = secret
        }, completion: completion)
    }

    /// Replaces the index entry; the secret too when one is given.
    func update(_ entry: PasswordEntry, secret: PasswordSecret?, reason: String,
                completion: @escaping (Result<Void, VaultError>) -> Void) {
        mutate(reason: reason, { index, secrets in
            guard let position = index.entries.firstIndex(where: { $0.id == entry.id }) else {
                throw VaultError.corrupt
            }
            var updated = entry
            updated.modified = Date()
            index.entries[position] = updated
            if let secret { secrets[entry.id] = secret }
        }, completion: completion)
    }

    func delete(ids: Set<UUID>, reason: String, completion: @escaping (Result<Void, VaultError>) -> Void) {
        mutate(reason: reason, { index, secrets in
            index.entries.removeAll { ids.contains($0.id) }
            index.passkeys.removeAll { ids.contains($0.id) }
            for id in ids {
                secrets[id] = nil
                secrets.passkeyKeys[id.uuidString] = nil
            }
        }, completion: completion)
    }

    /// Index-only, so it never prompts: the index key is this Mac's to use. Cheap
    /// enough (one small AES-GCM seal and a write) to stay synchronous.
    func markUsed(id: UUID) {
        load()
        if let position = index.entries.firstIndex(where: { $0.id == id }) {
            index.entries[position].lastUsed = Date()
        } else if let position = index.passkeys.firstIndex(where: { $0.id == id }) {
            index.passkeys[position].lastUsed = Date()
        } else {
            return
        }
        try? resealIndex()
        NotificationCenter.default.post(name: .passwordsDidChange, object: self)
    }

    private func resealIndex() throws {
        guard var file, let indexKey else { throw VaultError.notSetUp }
        file.index = try VaultCrypto.seal(try VaultCrypto.encode(index),
                                          key: indexKey, aad: VaultAAD.index)
        file.modified = Date()
        try write(file)
        self.file = file
    }

    // MARK: Recovery

    func replaceRecoveryKey(completion: @escaping (Result<String, VaultError>) -> Void) {
        exclusively(completion) { done in self.performReplaceRecoveryKey(completion: done) }
    }

    /// A new recovery key alone would not revoke the old one: it wrapped the same K,
    /// so the old key plus any older copy of the file (a Time Machine backup) yielded K,
    /// and K opened today's file, passwords saved after the rotation included. So the
    /// rotation re-keys the vault: fresh K and Ki, everything re-sealed under them.
    /// Wrapping a new K for Touch ID needs an authenticated context, so this always
    /// prompts, even while a cached key would otherwise do.
    private func performReplaceRecoveryKey(completion: @escaping (Result<String, VaultError>) -> Void) {
        load()
        guard let file, !needsRestore else {
            completion(.failure(needsRestore ? .enclaveKeyUnusable : .notSetUp))
            return
        }
        let currentIndex = index
        let recoveryKey = RecoveryKey.generate()
        let iterations = recoveryIterations
        let generation = lockGeneration
        authenticator.authenticate(reason: "change your Rocket Passwords recovery key") { [weak self] result in
            guard let self else { return }
            guard case .success(let context) = result else {
                if case .failure(let error) = result { completion(.failure(error)) }
                return
            }
            self.onQueue({ () -> (VaultFile, SymmetricKey, SymmetricKey) in
                let oldKey: SymmetricKey
                do {
                    oldKey = try VaultCrypto.unwrapGated(file.gated, enclave: self.enclave, context: context)
                } catch VaultError.corrupt {
                    throw VaultError.tampered
                }
                var secretsData = try VaultCrypto.open(file.secrets, key: oldKey, aad: VaultAAD.secrets)
                defer { secretsData.resetBytes(in: 0..<secretsData.count) }
                let secrets = try VaultCrypto.decode(VaultSecrets.self, from: secretsData)
                guard secrets.sealedIndex == currentIndex.withoutUsage else { throw VaultError.tampered }

                let newKey = SymmetricKey(size: .bits256)
                let newIndexKey = SymmetricKey(size: .bits256)
                var updated = file
                updated.silent = try VaultCrypto.wrap(newIndexKey, blob: file.silent.keyBlob,
                                                      enclave: self.enclave, aad: VaultAAD.silent)
                updated.indexKeyUnderVaultKey = try VaultCrypto.seal(newIndexKey.withUnsafeBytes { Data($0) },
                                                                     key: newKey, aad: VaultAAD.indexKey)
                updated.index = try VaultCrypto.seal(try VaultCrypto.encode(currentIndex),
                                                     key: newIndexKey, aad: VaultAAD.index)
                var newSecrets = try VaultCrypto.encode(secrets)
                defer { newSecrets.resetBytes(in: 0..<newSecrets.count) }
                updated.secrets = try VaultCrypto.seal(newSecrets, key: newKey, aad: VaultAAD.secrets)
                updated.recovery = try VaultCrypto.sealRecovery(
                    newKey, recoveryKeyBytes: RecoveryKey.normalize(recoveryKey)!, iterations: iterations)
                updated.recoveryCheck = try VaultCrypto.sealRecoveryCheck(for: updated.recovery, key: newKey)
                updated.modified = Date()
                return (try self.sealingGatedWrap(of: updated, vaultKey: newKey, context: context), newKey, newIndexKey)
            }, then: { outcome in
                switch outcome {
                case .failure(let error):
                    if case .tampered = error { self.requireRestore() }
                    completion(.failure(error))
                case .success(let (updated, newKey, newIndexKey)):
                    // On main, so nothing can overwrite the new wrap with a stale
                    // snapshot afterwards. A rotation the user was told is
                    // irreversible must not be the thing that silently didn't happen.
                    do {
                        try self.write(updated)
                    } catch {
                        completion(.failure(Self.wrap(error)))
                        return
                    }
                    self.file = updated
                    self.indexKey = newIndexKey
                    // The old K must not outlive the rotation either way.
                    self.cachedKey?.wipe()
                    self.cachedKey = nil
                    self.cache(newKey, unlockedSince: generation)
                    completion(.success(recoveryKey))
                }
            })
        }
    }

    /// Rebinds a vault to this Mac's enclave: opens K with the recovery key, Ki with K,
    /// creates fresh enclave keys, and rewrites every wrap. The recovery key itself is
    /// kept, so the same paper still works afterwards.
    func restore(recoveryKey: String, completion: @escaping (Result<Void, VaultError>) -> Void) {
        exclusively(completion) { done in self.performRestore(recoveryKey: recoveryKey, completion: done) }
    }

    private func performRestore(recoveryKey: String, completion: @escaping (Result<Void, VaultError>) -> Void) {
        guard enclave.isAvailable else { completion(.failure(.enclaveUnavailable)); return }
        guard let bytes = RecoveryKey.normalize(recoveryKey) else {
            completion(.failure(.wrongRecoveryKey))
            return
        }
        let iterations = recoveryIterations
        onQueue({ () -> (VaultFile, SymmetricKey, SymmetricKey, VaultIndex, Data) in
            guard let data = try? Data(contentsOf: self.fileURL),
                  let existing = try? VaultCrypto.decode(VaultFile.self, from: data) else {
                throw VaultError.corrupt
            }
            let vaultKey = try VaultCrypto.openRecovery(existing.recovery, recoveryKeyBytes: bytes)
            let restoredIndexKey = SymmetricKey(data: try VaultCrypto.open(
                existing.indexKeyUnderVaultKey, key: vaultKey, aad: VaultAAD.indexKey))
            let secrets = try VaultCrypto.decode(VaultSecrets.self, from: try VaultCrypto.open(
                existing.secrets, key: vaultKey, aad: VaultAAD.secrets))
            let filed = try? VaultCrypto.decode(VaultIndex.self, from: try VaultCrypto.open(
                existing.index, key: restoredIndexKey, aad: VaultAAD.index))
            // Without the sealed copy there is nothing to check the filed index
            // against, and anyone on this Mac can write that one (see `VaultFile`).
            guard let sealed = secrets.sealedIndex else { throw VaultError.legacyFormat }
            // The filed copy is only wanted for its `lastUsed` dates.
            let index = filed?.withoutUsage == sealed ? filed! : sealed
            // The key on paper keeps working: only the enclave wraps are replaced. It
            // just opened `existing.recovery`, which is what makes that wrap safe to vouch for.
            let rebuilt = try self.makeFile(vaultKey: vaultKey, indexKey: restoredIndexKey,
                                            recoveryKeyBytes: bytes, index: index, secrets: secrets,
                                            iterations: iterations, keeping: existing.recovery)
            return (rebuilt, vaultKey, restoredIndexKey, index, Self.digest(data))
        }, then: { [weak self] prepared in
            guard let self else { return }
            switch prepared {
            case .failure(let error):
                completion(.failure(error))
            case .success(let (draft, vaultKey, restoredIndexKey, index, readDigest)):
                self.authenticator.authenticate(reason: "restore Rocket Passwords on this Mac") { authResult in
                    switch authResult {
                    case .failure(let error):
                        completion(.failure(error))
                    case .success(let context):
                        // The enclave round trip stays on the queue (it can raise its
                        // own dialog); the write happens on main, where every other
                        // write to this file happens.
                        self.onQueue({
                            try self.sealingGatedWrap(of: draft, vaultKey: vaultKey, context: context)
                        }, then: { writeResult in
                            switch writeResult {
                            case .failure(let error):
                                completion(.failure(error))
                            case .success(let sealed):
                                do {
                                    try self.write(sealed, replacing: readDigest)
                                } catch {
                                    completion(.failure(Self.wrap(error)))
                                    return
                                }
                                self.file = sealed
                                self.indexKey = restoredIndexKey
                                self.index = index
                                self.needsRestore = false
                                self.loaded = true
                                NotificationCenter.default.post(name: .passwordsDidChange, object: self)
                                completion(.success(()))
                            }
                        })
                    }
                }
            }
        })
    }

    // MARK: Disk

    /// Writes only over the bytes this instance expects, `diskDigest` unless a caller
    /// read the file itself (restore) or expects none (setup). The check and the write
    /// happen under an exclusive lock on a sibling file, so two Rocket processes cannot
    /// both pass the check and then overwrite each other.
    private func write(_ file: VaultFile) throws {
        try write(file, replacing: diskDigest)
    }

    private func write(_ file: VaultFile, replacing expected: Data?) throws {
        let data: Data
        do {
            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            data = try JSONEncoder().encode(file)
        } catch {
            throw VaultError.io(error)
        }
        let lockPath = fileURL.path + ".lock"
        let lock = open(lockPath, O_CREAT | O_RDWR | O_EXLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw VaultError.io(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)) }
        defer { close(lock) }
        let onDisk = (try? Data(contentsOf: fileURL)).map(Self.digest)
        guard onDisk == expected else {
            // Someone else's version is on disk. Forget ours so the next read takes theirs.
            reloadFromDisk()
            throw VaultError.changedElsewhere
        }
        do {
            try data.write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            throw VaultError.io(error)
        }
        diskDigest = Self.digest(data)
    }

    private func reloadFromDisk() {
        loaded = false
        file = nil
        indexKey = nil
        index = VaultIndex()
        needsRestore = false
        diskDigest = nil
        NotificationCenter.default.post(name: .passwordsDidChange, object: self)
    }

    private static func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    /// One vault operation at a time. Each reads `file` and `index` when it starts and
    /// writes a successor at the end; two in flight meant the later write discarded the
    /// earlier one while both reported success, and a save overlapping a recovery-key
    /// rotation put the old key back.
    private func exclusively<T>(_ completion: @escaping (Result<T, VaultError>) -> Void,
                                _ operation: @escaping (@escaping (Result<T, VaultError>) -> Void) -> Void) {
        let run = { [weak self] in
            guard let self else { return }
            self.operationRunning = true
            operation { result in
                self.operationRunning = false
                if !self.pendingOperations.isEmpty { self.pendingOperations.removeFirst()() }
                completion(result)
            }
        }
        if operationRunning { pendingOperations.append(run) } else { run() }
    }

    private static func wrap(_ error: Error) -> VaultError {
        (error as? VaultError) ?? .io(error)
    }
}
