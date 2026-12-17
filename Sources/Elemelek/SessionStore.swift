import Foundation
import Security
import MatrixRustSDK

struct StoredSession: Codable, Sendable {
    var accessToken: String
    var refreshToken: String?
    var userId: String
    var deviceId: String
    var homeserverUrl: String
}

/// Keeps the login in the Keychain, so the tokens are not left in a file anyone who can read the disk can read.
/// A `session.json` from an earlier version is moved into the Keychain on first load and deleted.
struct SessionStore: Sendable {
    private let service = "rest.bosco.elemelek"
    private let account = "session"
    /// Where an earlier version kept the session; only read to migrate it.
    let legacyFile: URL

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    func load() -> StoredSession? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecSuccess, let data = out as? Data,
           let session = try? JSONDecoder().decode(StoredSession.self, from: data) {
            return session
        }
        if status != errSecItemNotFound {
            Log.session.error("Keychain read failed (OSStatus \(status, privacy: .public))")
        }
        guard let data = try? Data(contentsOf: legacyFile),
              let session = try? JSONDecoder().decode(StoredSession.self, from: data) else { return nil }
        if save(session) { try? FileManager.default.removeItem(at: legacyFile) }
        return session
    }

    @discardableResult
    func save(_ session: StoredSession) -> Bool {
        guard let data = try? JSONEncoder().encode(session) else { return false }
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        if updateStatus == errSecItemNotFound {
            var q = query
            for (k, v) in attrs { q[k] = v }
            let addStatus = SecItemAdd(q as CFDictionary, nil)
            if addStatus != errSecSuccess {
                Log.session.error("Keychain add failed (OSStatus \(addStatus, privacy: .public))")
            }
            return addStatus == errSecSuccess
        }
        Log.session.error("Keychain update failed (OSStatus \(updateStatus, privacy: .public))")
        return false
    }

    func clear() {
        SecItemDelete(query as CFDictionary)
        try? FileManager.default.removeItem(at: legacyFile)
    }
}

/// Persists rotated access/refresh tokens back to Keychain when the SDK refreshes a session.
final class KeychainSessionDelegate: ClientSessionDelegate, Sendable {
    private let store: SessionStore
    init(store: SessionStore) { self.store = store }

    func retrieveSessionFromKeychain(userId: String) throws -> Session {
        guard let s = store.load(), s.userId == userId else {
            throw NSError(domain: "rest.bosco.elemelek.session", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "No stored session for \(userId)"])
        }
        return Session(accessToken: s.accessToken, refreshToken: s.refreshToken,
                       userId: s.userId, deviceId: s.deviceId, homeserverUrl: s.homeserverUrl,
                       oauthData: nil, slidingSyncVersion: .native)
    }

    func saveSessionInKeychain(session: Session) {
        let stored = StoredSession(accessToken: session.accessToken, refreshToken: session.refreshToken,
                                   userId: session.userId, deviceId: session.deviceId, homeserverUrl: session.homeserverUrl)
        if !store.save(stored) {
            Log.session.error("could not save refreshed session to the Keychain")
        }
    }
}
