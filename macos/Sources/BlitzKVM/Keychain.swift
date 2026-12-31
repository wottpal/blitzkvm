import Foundation
import JetKVMCore
import Security

/// The app's secrets in the login keychain (generic password items): device
/// passwords (service xyz.scio.blitzkvm, account = the JetKVM device ID) and
/// the API tokens of agent connections (xyz.scio.blitzkvm.agents, account =
/// AgentGrant.account). The file-based keychain needs no provisioning
/// profile, unlike the data-protection one.
enum Keychain {
    static let service = "xyz.scio.blitzkvm"
    /// Apart for a test's own folder (AppFolder), so tests never touch the
    /// user's tokens.
    static var agentService: String { service + (AppFolder.isOverridden ? ".agents-test" : ".agents") }

    static func password(account: String) -> String? { read(service, account) }
    @discardableResult
    static func setPassword(_ password: String, account: String) -> Bool { store(password, service, account, label: "BlitzKVM (\(account))") }
    /// Whether it is gone.
    @discardableResult
    static func deletePassword(account: String) -> Bool { delete(service, account) }
    /// Like password(account:), but a keychain that can't be read (a locked
    /// iPhone) isn't one without the password.
    static func findPassword(account: String) throws -> String? { try find(service, account) }

    static func agentSecret(account: String) -> String? { read(agentService, account) }
    static func setAgentSecret(_ secret: String, account: String) -> Bool { store(secret, agentService, account, label: "BlitzKVM agent access") }
    /// Whether it is gone.
    static func deleteAgentSecret(account: String) -> Bool { delete(agentService, account) }

    /// The accounts with a secret (not the secrets: this never asks).
    static func agentAccounts() -> [String] {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: agentService,
                                      kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll]
        var items: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess else { return [] }
        return (items as? [[CFString: Any]] ?? []).compactMap { $0[kSecAttrAccount] as? String }
    }

    struct Unreadable: Error { let status: OSStatus }

    private static func read(_ service: String, _ account: String) -> String? { try? find(service, account) }

    private static func find(_ service: String, _ account: String) throws -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw Unreadable(status: status) }
        return String(data: data, encoding: .utf8)
    }

    private static func store(_ secret: String, _ service: String, _ account: String, label: String) -> Bool {
        let base: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        let data = Data(secret.utf8)
        let update: [CFString: Any] = [kSecValueData: data]
        let status = SecItemUpdate(base as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var add = base
        add[kSecValueData] = data
        add[kSecAttrLabel] = label
        #if os(macOS)
        add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
        #else
        // On this iPhone, unlocked: never in a backup or on another device.
        add[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #endif
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    private static func delete(_ service: String, _ account: String) -> Bool {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
