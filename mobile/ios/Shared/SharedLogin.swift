import Foundation
import Security

/// The access token the share extension posts with. It lives in the Keychain,
/// in the group the app and its extensions already share.
enum SharedLogin {
    private static let item: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "com.lab1908.instadamn.share",
        kSecAttrAccount: "access_token",
        kSecAttrAccessGroup: "group.com.lab1908.instadamn",
    ]

    static var token: String? {
        var found: CFTypeRef?
        let query = item.merging([kSecReturnData: true]) { $1 }
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess,
              let data = found as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(_ token: String) -> Bool {
        clear()
        let entry = item.merging([
            kSecValueData: Data(token.utf8),
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]) { $1 }
        return SecItemAdd(entry as CFDictionary, nil) == errSecSuccess
    }

    static func clear() {
        SecItemDelete(item as CFDictionary)
    }
}
