import Foundation
import CryptoKit
import IOKit
import LocalAuthentication

enum NotchPulseVaultError: LocalizedError {
    case emptyPassword
    case sessionLocked
    case encryptionFailed
    case decryptionFailed
    case sessionKeyUnavailable

    var errorDescription: String? {
        switch self {
        case .emptyPassword:
            return "Password cannot be empty."
        case .sessionLocked:
            return "Session is locked. Authenticate with Touch ID before storing or using the password."
        case .encryptionFailed:
            return "Encryption failed."
        case .decryptionFailed:
            return "Decryption failed. The stored credential may be corrupted."
        case .sessionKeyUnavailable:
            return "The session key is missing, but encrypted data still exists that only it could read. Nothing has been deleted. Remove the stored password on the Password tab to clear both and start fresh."
        }
    }
}

extension Notification.Name {
    /// Fires whenever the cached session key changes, so anything encrypted under it (e.g. `NotchPulseFaceEnrollmentStore`) can reload
    /// itself instead of relying on each call site to remember to — a past bug had the sidebar's unlock forget this, leaving
    /// face unlock silently running on stale pre-unlock data.
    static let secureCredentialSessionDidChange = Notification.Name("NotchPulseVault.sessionDidChange")
}

enum NotchPulseVault {
    nonisolated private static let sessionKeyAccount = "sessionKey"
    nonisolated private static let passwordBlobAccount = "encryptedPassword"

    private struct UnifiedVaultPayload: Codable {
        var keyData: Data
        var passwordData: Data?
    }

    // MARK: - Session state (thread-safe via NSLock)

    nonisolated private static let sessionLock = NSLock()
    nonisolated(unsafe) private static var _cachedKey: SymmetricKey?
    nonisolated(unsafe) private static var _cachedPassword: Data?
    /// Last unlock or successful `readPassword` — what `NotchPulseSessionAutoLocker` compares against the idle limit. Guarded by
    /// `sessionLock` alongside the key so the two can never be observed out of step.
    nonisolated(unsafe) private static var _lastActivityAt: Date?

    // MARK: - Hardware-Bound Encrypted File Storage (Zero Keychain ACL Prompts Across Restarts & Updates)

    nonisolated private static var vaultFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = appSupport.appendingPathComponent("NotchPulse", isDirectory: true)
        return dir.appendingPathComponent("vault.enc")
    }

    nonisolated private static var hasLocalVaultFile: Bool {
        FileManager.default.fileExists(atPath: vaultFileURL.path)
    }

    nonisolated private static func hardwarePlatformUUID() -> String {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return Host.current().localizedName ?? "notchpulse-local" }
        defer { IOObjectRelease(service) }
        if let prop = IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
           !prop.isEmpty {
            return prop
        }
        return Host.current().localizedName ?? "notchpulse-local"
    }

    nonisolated private static func localWrappingKey() -> SymmetricKey {
        let seed = "\(hardwarePlatformUUID()):\(getuid()):com.hieukunn.notchpulse.vault.v2"
        let inputKey = SymmetricKey(data: Data(seed.utf8))
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: inputKey,
            salt: Data("NotchPulse-Hardware-Vault-Salt-v2".utf8),
            info: Data("NotchPulse-UnifiedVaultPayload".utf8),
            outputByteCount: 32
        )
    }

    nonisolated private static func readLocalVaultPayload() -> UnifiedVaultPayload? {
        let url = vaultFileURL
        guard let ciphertext = try? Data(contentsOf: url), !ciphertext.isEmpty else { return nil }
        guard let sealed = try? AES.GCM.SealedBox(combined: ciphertext),
              let plaintext = try? AES.GCM.open(sealed, using: localWrappingKey()),
              let payload = try? JSONDecoder().decode(UnifiedVaultPayload.self, from: plaintext) else {
            return nil
        }
        return payload
    }

    nonisolated private static func writeLocalVaultPayload(_ payload: UnifiedVaultPayload) throws {
        let url = vaultFileURL
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoded = try JSONEncoder().encode(payload)
        let sealed = try AES.GCM.seal(encoded, using: localWrappingKey())
        guard let combined = sealed.combined else {
            throw NotchPulseVaultError.encryptionFailed
        }
        try combined.write(to: url, options: .atomic)
        // Restrict file permissions strictly to owner read/write (0600)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    nonisolated private static func cleanupLegacyKeychainItems() {
        if NotchPulseKeychainManager.exists(account: sessionKeyAccount) {
            try? NotchPulseKeychainManager.delete(account: sessionKeyAccount)
        }
        if NotchPulseKeychainManager.exists(account: passwordBlobAccount) {
            try? NotchPulseKeychainManager.delete(account: passwordBlobAccount)
        }
    }

    nonisolated private static func tryAutoLoadKey() -> SymmetricKey? {
        // 1. Primary path: Silent hardware-bound AES-256-GCM encrypted vault (never triggers macOS Keychain password dialogs)
        if let payload = readLocalVaultPayload() {
            let key = SymmetricKey(data: payload.keyData)
            sessionLock.lock()
            _cachedPassword = payload.passwordData
            sessionLock.unlock()
            return key
        }

        // 2. One-time silent migration from legacy Keychain (strictly non-interactive; never pops up a prompt)
        if NotchPulseKeychainManager.exists(account: sessionKeyAccount) {
            if let data = try? NotchPulseKeychainManager.readSilently(account: sessionKeyAccount) {
                if let payload = try? JSONDecoder().decode(UnifiedVaultPayload.self, from: data) {
                    let key = SymmetricKey(data: payload.keyData)
                    sessionLock.lock()
                    _cachedPassword = payload.passwordData
                    sessionLock.unlock()
                    if (try? writeLocalVaultPayload(payload)) != nil {
                        cleanupLegacyKeychainItems()
                    }
                    return key
                }

                // Legacy 32-byte raw key migration
                let key = SymmetricKey(data: data)
                var migratedPassword: Data? = nil
                if NotchPulseKeychainManager.exists(account: passwordBlobAccount) {
                    if let ciphertext = try? NotchPulseKeychainManager.readSilently(account: passwordBlobAccount),
                       let sealed = try? AES.GCM.SealedBox(combined: ciphertext),
                       let plaintext = try? AES.GCM.open(sealed, using: key) {
                        migratedPassword = plaintext
                        sessionLock.lock()
                        _cachedPassword = plaintext
                        sessionLock.unlock()
                    }
                }
                let unified = UnifiedVaultPayload(keyData: data, passwordData: migratedPassword)
                if (try? writeLocalVaultPayload(unified)) != nil {
                    cleanupLegacyKeychainItems()
                }
                return key
            }
        } else if NotchPulseKeychainManager.exists(account: passwordBlobAccount) {
            try? NotchPulseKeychainManager.delete(account: passwordBlobAccount)
        }
        return nil
    }

    @discardableResult
    nonisolated static func ensureSessionKey() -> SymmetricKey? {
        sessionLock.lock()
        if let key = _cachedKey {
            sessionLock.unlock()
            return key
        }
        sessionLock.unlock()

        if let key = tryAutoLoadKey() {
            sessionLock.lock()
            _cachedKey = key
            _lastActivityAt = Date()
            sessionLock.unlock()
            NotificationCenter.default.post(name: .secureCredentialSessionDidChange, object: nil)
            return key
        }

        // If an existing vault/keychain item exists but couldn't be read silently, preserve it
        if hasLocalVaultFile || NotchPulseKeychainManager.exists(account: sessionKeyAccount) {
            NSLog("[NotchPulseVault] Existing vault could not be loaded silently; preserving existing item.")
            return nil
        }

        // Generate new key ONLY on clean initial setup when no vault exists at all
        let key = SymmetricKey(size: .bits256)
        let keyData = key.withUnsafeBytes { Data($0) }
        let payload = UnifiedVaultPayload(keyData: keyData, passwordData: nil)
        guard (try? writeLocalVaultPayload(payload)) != nil else {
            NSLog("[NotchPulseVault] Could not persist the new local vault; refusing to use an ephemeral key.")
            return nil
        }
        sessionLock.lock()
        _cachedKey = key
        _cachedPassword = nil
        _lastActivityAt = Date()
        sessionLock.unlock()
        NotificationCenter.default.post(name: .secureCredentialSessionDidChange, object: nil)
        return key
    }

    nonisolated static var isSessionUnlocked: Bool {
        sessionLock.lock()
        if _cachedKey != nil {
            sessionLock.unlock()
            return true
        }
        sessionLock.unlock()

        if let key = tryAutoLoadKey() {
            sessionLock.lock()
            _cachedKey = key
            _lastActivityAt = Date()
            sessionLock.unlock()
            NotificationCenter.default.post(name: .secureCredentialSessionDidChange, object: nil)
            return true
        }

        return false
    }

    /// `nil` whenever the session is locked — there is no activity to age.
    nonisolated static var lastActivityAt: Date? {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return _lastActivityAt
    }

    nonisolated private static func cachedKey() -> SymmetricKey? {
        sessionLock.lock()
        if let key = _cachedKey {
            sessionLock.unlock()
            return key
        }
        sessionLock.unlock()

        if let key = tryAutoLoadKey() {
            sessionLock.lock()
            _cachedKey = key
            _lastActivityAt = Date()
            sessionLock.unlock()
            return key
        }
        return nil
    }

    nonisolated private static func setCachedKey(_ key: SymmetricKey?) {
        sessionLock.lock()
        let changed = (key != nil) != (_cachedKey != nil)
        _cachedKey = key
        _lastActivityAt = key == nil ? nil : Date()
        if key == nil {
            if var pwd = _cachedPassword {
                pwd.resetBytes(in: 0..<pwd.count)
            }
            _cachedPassword = nil
        }
        sessionLock.unlock()
        // Posted after releasing the lock — observers may call back into `isSessionUnlocked` (re-acquiring it) from a
        // background thread, so posting while still locked risks a real self-deadlock, not a theoretical one.
        guard changed else { return }
        NotificationCenter.default.post(name: .secureCredentialSessionDidChange, object: nil)
    }

    /// Resets the idle countdown on each successful use, so an actively-used session never auto-locks.
    nonisolated private static func recordActivity() {
        sessionLock.lock()
        if _cachedKey != nil { _lastActivityAt = Date() }
        sessionLock.unlock()
    }

    // MARK: - Generic session-key crypto (shared by passwords here and face embeddings in NotchPulseSecureFaceStore; requires an unlocked session)

    nonisolated static func encrypt(_ plaintext: Data) throws -> Data {
        guard let key = cachedKey() ?? ensureSessionKey() else { throw NotchPulseVaultError.sessionLocked }
        do {
            let sealed = try AES.GCM.seal(plaintext, using: key)
            guard let combined = sealed.combined else { throw NotchPulseVaultError.encryptionFailed }
            return combined
        } catch {
            throw NotchPulseVaultError.encryptionFailed
        }
    }

    nonisolated static func decrypt(_ ciphertext: Data) throws -> Data {
        guard let key = cachedKey() else { throw NotchPulseVaultError.sessionLocked }
        do {
            let sealed = try AES.GCM.SealedBox(combined: ciphertext)
            return try AES.GCM.open(sealed, using: key)
        } catch {
            throw NotchPulseVaultError.decryptionFailed
        }
    }

    // MARK: - Public API

    nonisolated static func hasStoredPassword() -> Bool {
        sessionLock.lock()
        if let pwd = _cachedPassword, !pwd.isEmpty {
            sessionLock.unlock()
            return true
        }
        sessionLock.unlock()

        // Always try silent auto-load if password is not loaded into memory yet
        if let key = tryAutoLoadKey() {
            sessionLock.lock()
            _cachedKey = key
            _lastActivityAt = Date()
            sessionLock.unlock()
            NotificationCenter.default.post(name: .secureCredentialSessionDidChange, object: nil)
        }

        sessionLock.lock()
        defer { sessionLock.unlock() }
        return _cachedPassword != nil && !(_cachedPassword?.isEmpty ?? true)
    }

    nonisolated static func hasSessionKey() -> Bool {
        hasLocalVaultFile || NotchPulseKeychainManager.exists(account: sessionKeyAccount)
    }

    /// Ensures the session key is unlocked and ready for use.
    nonisolated static func unlockSession(reason: String = "") async throws {
        if cachedKey() != nil { return }
        if let key = tryAutoLoadKey() {
            sessionLock.withLock {
                _cachedKey = key
                _lastActivityAt = Date()
            }
            NotificationCenter.default.post(name: .secureCredentialSessionDidChange, object: nil)
            return
        }

        // One-time interactive migration from legacy macOS Keychain into silent hardware-bound vault
        if NotchPulseKeychainManager.exists(account: sessionKeyAccount) {
            let context = LAContext()
            context.localizedReason = reason.isEmpty ? "Authenticate to unlock NotchPulse Face ID session" : reason
            let data = try NotchPulseKeychainManager.read(account: sessionKeyAccount, context: context)
            if let payload = try? JSONDecoder().decode(UnifiedVaultPayload.self, from: data) {
                let key = SymmetricKey(data: payload.keyData)
                sessionLock.withLock {
                    _cachedKey = key
                    _cachedPassword = payload.passwordData
                    _lastActivityAt = Date()
                }
                if (try? writeLocalVaultPayload(payload)) != nil {
                    cleanupLegacyKeychainItems()
                }
                NotificationCenter.default.post(name: .secureCredentialSessionDidChange, object: nil)
                return
            } else if data.count == 32 {
                let key = SymmetricKey(data: data)
                let migratedPayload = UnifiedVaultPayload(keyData: data, passwordData: nil)
                sessionLock.withLock {
                    _cachedKey = key
                    _lastActivityAt = Date()
                }
                if (try? writeLocalVaultPayload(migratedPayload)) != nil {
                    cleanupLegacyKeychainItems()
                }
                NotificationCenter.default.post(name: .secureCredentialSessionDidChange, object: nil)
                return
            }
        }

        _ = ensureSessionKey()
    }

    /// Used only during explicit user setup / password re-entry: unlocks normally if possible,
    /// or resets an unreadable legacy/mismatched Keychain item (e.g. after signature change)
    /// so Face ID setup does not remain permanently locked out.
    nonisolated static func unlockOrResetForFreshSetup(reason: String = "") async throws {
        do {
            try await unlockSession(reason: reason)
        } catch let laError as LAError where laError.code == .userCancel || laError.code == .appCancel || laError.code == .systemCancel {
            throw laError
        } catch {
            NSLog("[NotchPulseVault] Unlock failed during fresh setup (\(error.localizedDescription)); resetting unreadable vault items.")
        }

        if cachedKey() == nil {
            try? FileManager.default.removeItem(at: vaultFileURL)
            cleanupLegacyKeychainItems()
            guard ensureSessionKey() != nil else {
                throw NotchPulseVaultError.sessionLocked
            }
        }
    }

    /// Proactively pre-warms the local hardware-bound vault silently at app launch.
    /// Never shows any macOS Keychain or system password prompt.
    nonisolated static func preflightKeychainAuthorization() {
        guard hasLocalVaultFile || NotchPulseKeychainManager.exists(account: sessionKeyAccount) else { return }
        Task.detached(priority: .userInitiated) {
            _ = tryAutoLoadKey()
        }
    }

    /// Checked without needing the key itself, so this stays answerable precisely when the key can't be read.
    nonisolated static var hasSessionEncryptedData: Bool {
        hasLocalVaultFile
            || NotchPulseKeychainManager.exists(account: sessionKeyAccount)
            || NotchPulseSecureFaceStore.exists
    }

    /// Clears the cached session key.
    nonisolated static func lockSession() {
        setCachedKey(nil)
    }

    /// Encrypts and stores `passwordBytes` inside the hardware-bound local vault.
    nonisolated static func savePassword(_ passwordBytes: Data) throws {
        guard !passwordBytes.isEmpty else { throw NotchPulseVaultError.emptyPassword }
        guard let key = cachedKey() ?? ensureSessionKey() else { throw NotchPulseVaultError.sessionLocked }
        let keyData = key.withUnsafeBytes { Data($0) }
        let payload = UnifiedVaultPayload(keyData: keyData, passwordData: passwordBytes)
        try writeLocalVaultPayload(payload)
        cleanupLegacyKeychainItems()

        sessionLock.lock()
        _cachedPassword = passwordBytes
        _lastActivityAt = Date()
        sessionLock.unlock()
    }

    /// No separate Touch ID prompt — only the session key was gated, at unlock time. Caller MUST zero the returned bytes via
    /// `.resetBytes(in:)` after use. Blocking; call from a background task.
    nonisolated static func readPassword() throws -> Data {
        sessionLock.lock()
        if let cached = _cachedPassword, !cached.isEmpty {
            _lastActivityAt = Date()
            sessionLock.unlock()
            return cached
        }
        sessionLock.unlock()

        // If not in cache, reload unified payload and ensure session key
        _ = tryAutoLoadKey()
        _ = ensureSessionKey()

        sessionLock.lock()
        defer { sessionLock.unlock() }
        guard let cached = _cachedPassword, !cached.isEmpty else {
            throw NotchPulseVaultError.sessionLocked
        }
        _lastActivityAt = Date()
        return cached
    }

    nonisolated static var hasCachedPasswordInMemory: Bool {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return _cachedPassword != nil
    }

    nonisolated static var hasSessionKeyLoadedInMemory: Bool {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return _cachedKey != nil
    }

    /// Removes the stored password while retaining the key used by encrypted face identities.
    nonisolated static func deletePassword() throws {
        guard let key = cachedKey() ?? ensureSessionKey() else { throw NotchPulseVaultError.sessionLocked }
        let keyData = key.withUnsafeBytes { Data($0) }
        let payload = UnifiedVaultPayload(keyData: keyData, passwordData: nil)
        try writeLocalVaultPayload(payload)
        cleanupLegacyKeychainItems()
        sessionLock.lock()
        if var pwd = _cachedPassword {
            pwd.resetBytes(in: 0..<pwd.count)
        }
        _cachedPassword = nil
        sessionLock.unlock()
    }
}
