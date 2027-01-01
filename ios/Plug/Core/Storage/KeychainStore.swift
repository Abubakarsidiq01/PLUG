import Foundation
import Security

/// Tokens live in the Keychain. Never UserDefaults, never a plist, never a file, never a
/// log line, never an analytics property, never a crash breadcrumb (manual.docx 20.2).
///
/// The accessibility class matters as much as the choice of the Keychain itself:
/// `AfterFirstUnlockThisDeviceOnly` keeps the item out of an iCloud or iTunes backup and
/// out of reach before the device has been unlocked once since boot. A session that can be
/// restored from somebody's backup is not really revocable.
protocol CredentialStore {
    func save(_ data: Data, account: String) throws
    func read(account: String) throws -> Data?
    func delete(account: String) throws
    func deleteAll() throws
}

extension CredentialStore {
    /// Keychain items outlive the app, UserDefaults does not. With no marker this is a new
    /// install, and whatever an earlier one left behind is removed before it can be restored.
    func clearAfterReinstall(defaults: UserDefaults = .standard) {
        let marker = "plug.has_run"
        guard !defaults.bool(forKey: marker) else { return }
        // Any setting PLUG saved earlier means an update from a build that had no marker.
        let isUpdate = defaults.dictionaryRepresentation().keys.contains { $0 == "lastAuthMethod" || $0.hasPrefix("plug.") }
        if !isUpdate {
            do {
                // Before the first unlock UserDefaults can look empty too. The Keychain then refuses this read.
                _ = try read(account: SessionStore.account)
                try deleteAll()
            } catch { return }
        }
        defaults.set(true, forKey: marker)
    }
}

enum KeychainError: Error, Equatable {
    case unableToSave(OSStatus)
    case unableToRead(OSStatus)
    case unableToDelete(OSStatus)
}

struct KeychainStore: CredentialStore {
    var service = "app.plug.tokens"

    func save(_ data: Data, account: String) throws {
        var query = self.query(account: account)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        // Update the value and accessibility together. Deleting first loses the existing
        // session if the replacement cannot be saved (for example while the device locks).
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = SecItemUpdate(self.query(account: account) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(query as CFDictionary, nil) }
        guard status == errSecSuccess else { throw KeychainError.unableToSave(status) }
    }

    func read(account: String) throws -> Data? {
        var query = self.query(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.unableToRead(status) }
        return item as? Data
    }

    func delete(account: String) throws {
        let status = SecItemDelete(self.query(account: account) as CFDictionary)
        // Deleting something that is not there is the outcome the caller wanted.
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unableToDelete(status)
        }
    }

    func deleteAll() throws {
        let query = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as [String: Any]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unableToDelete(status)
        }
    }

    private func query(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}
