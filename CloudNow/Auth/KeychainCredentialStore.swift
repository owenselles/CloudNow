import Foundation
import Security

nonisolated enum CloudCredentialNamespace: String, Sendable {
    case geForceNow = "gfn-auth-session"
    case xboxCloudGaming = "xbox-auth-session"
    case boosteroid = "boosteroid-auth-session"
}

nonisolated struct KeychainCredentialStore: SecureCredentialStore {
    private let namespace: CloudCredentialNamespace
    private let service: String

    init(namespace: CloudCredentialNamespace = .geForceNow, service: String = KeychainService.service) {
        self.namespace = namespace
        self.service = service
    }

    func load() throws -> Data {
        try KeychainService.load(namespace: namespace, service: service)
    }

    func save(_ data: Data) throws {
        try KeychainService.save(data, namespace: namespace, service: service)
    }

    func delete() throws {
        try KeychainService.delete(namespace: namespace, service: service)
    }
}

nonisolated enum KeychainService {
    static let service = "com.owenselles.CloudNow"

    static func save(
        _ data: Data,
        namespace: CloudCredentialNamespace,
        service: String
    ) throws {
        let query = query(namespace: namespace, service: service)
        if namespace == .boosteroid {
            let update = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
            if update == errSecSuccess {
                return
            }
            guard update == errSecItemNotFound else { throw KeychainError.saveFailed(update) }
        } else {
            SecItemDelete(query as CFDictionary)
        }
        var attributes = query
        attributes[kSecValueData] = data
        attributes[kSecAttrAccessible] = accessibility(for: namespace)
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.saveFailed(status)
        }
    }

    static func load(namespace: CloudCredentialNamespace, service: String) throws -> Data {
        var query = query(namespace: namespace, service: service)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            throw KeychainError.loadFailed(status)
        }
        return data
    }

    static func delete(namespace: CloudCredentialNamespace, service: String) throws {
        let status = SecItemDelete(query(namespace: namespace, service: service) as CFDictionary)
        try validateDeleteStatus(status)
    }

    static func validateDeleteStatus(_ status: OSStatus) throws {
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.deleteFailed(status)
        }
    }

    static func accessibility(
        for namespace: CloudCredentialNamespace
    ) -> CFString {
        switch namespace {
        case .geForceNow:
            // Preserve the latest-main GFN Keychain contract and its existing
            // credential data. Namespace queries remain unchanged.
            kSecAttrAccessibleAfterFirstUnlock
        case .xboxCloudGaming, .boosteroid:
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
    }

    private static func query(
        namespace: CloudCredentialNamespace, service: String
    ) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: namespace.rawValue,
        ]
    }

    enum KeychainError: Error {
        case saveFailed(OSStatus)
        case loadFailed(OSStatus)
        case deleteFailed(OSStatus)
    }
}
