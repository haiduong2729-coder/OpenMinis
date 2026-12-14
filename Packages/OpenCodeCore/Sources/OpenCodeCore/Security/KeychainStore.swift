import Foundation
import Security

/// Lưu secret trong iOS Keychain (`kSecClassGenericPassword`).
///
/// Spec bắt buộc: **API key của provider và khoá pair iCTRL chỉ nằm trong Keychain**,
/// không bao giờ ghi plaintext vào UserDefaults hay file `opencode.json` export.
public struct KeychainStore: Sendable {
    public let service: String

    public init(service: String) {
        self.service = service
    }

    public func set(_ data: Data, for account: String) throws {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)

        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw OpenCodeError.keychain(updateStatus)
        }

        query[kSecValueData as String] = data
        #if os(iOS)
        // Chỉ có ý nghĩa trên iOS; macOS trả errSecParam với một số giá trị.
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        let addStatus = SecItemAdd(query as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw OpenCodeError.keychain(addStatus) }
    }

    public func data(for account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw OpenCodeError.keychain(status) }
        return item as? Data
    }

    public func string(for account: String) -> String? {
        guard let data = try? data(for: account) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func setString(_ value: String, for account: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw OpenCodeError.keychain(errSecParam)
        }
        try set(data, for: account)
    }

    public func delete(_ account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw OpenCodeError.keychain(status)
        }
    }

    /// Liệt kê account đang có (dùng cho màn "Disconnect all" / danh sách provider).
    public func accounts() -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var items: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess,
              let list = items as? [[String: Any]] else { return [] }
        return list.compactMap { $0[kSecAttrAccount as String] as? String }
    }
}

/// Tên account dùng thống nhất giữa các tầng.
public enum KeychainAccount {
    public static func providerAPIKey(_ providerID: String) -> String { "provider.\(providerID).apikey" }
    public static func providerOAuth(_ providerID: String) -> String { "provider.\(providerID).oauth" }
    public static let ictrlPairRecord = "pair-record"
}
