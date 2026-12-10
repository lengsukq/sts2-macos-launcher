import Foundation
import Security

public struct SteamSecretCredentials: Codable, Sendable, Equatable {
    public let accountName: String
    public let refreshToken: String
    public let guardData: String?

    public init(accountName: String, refreshToken: String, guardData: String? = nil) {
        self.accountName = accountName
        self.refreshToken = refreshToken
        self.guardData = guardData
    }
}

/// Stores Steam refresh tokens and Steam Guard machine tokens inside macOS Keychain
/// instead of persisting plaintext credentials in launcher-config.json.
public struct SteamKeychainStore: Sendable {
    public static let defaultService = "io.github.lengsukq.sts2-macos-launcher.steam"

    private let service: String

    public init(service: String = SteamKeychainStore.defaultService) {
        self.service = service
    }

    public func save(_ credentials: SteamSecretCredentials) throws {
        let trimmedAccount = credentials.accountName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAccount.isEmpty, !credentials.refreshToken.isEmpty else {
            throw LauncherError(
                title: "保存 Steam 凭据失败",
                detail: "账号名称或 RefreshToken 为空。",
                recoverySuggestionText: "请重新完成 Steam 登录。"
            )
        }

        let payload = SteamSecretCredentials(
            accountName: trimmedAccount,
            refreshToken: credentials.refreshToken,
            guardData: credentials.guardData
        )
        let data = try JSONEncoder().encode(payload)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: trimmedAccount
        ]

        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        if updateStatus != errSecItemNotFound {
            throw keychainError("更新钥匙串凭据失败", status: updateStatus)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        addQuery[kSecAttrLabel as String] = "STS2MacLauncher Steam (\(trimmedAccount))"

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw keychainError("写入钥匙串凭据失败", status: addStatus)
        }
    }

    public func load(accountName: String) -> SteamSecretCredentials? {
        let trimmedAccount = accountName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAccount.isEmpty else {
            return nil
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: trimmedAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(SteamSecretCredentials.self, from: data)
    }

    public func delete(accountName: String) {
        let trimmedAccount = accountName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAccount.isEmpty else {
            return
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: trimmedAccount
        ]
        _ = SecItemDelete(query as CFDictionary)
    }

    private func keychainError(_ title: String, status: OSStatus) -> LauncherError {
        let message = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
        return LauncherError(
            title: title,
            detail: "macOS 钥匙串返回错误：\(message) (\(status))",
            recoverySuggestionText: "请确认当前登录会话允许访问 macOS 钥匙串后重试。"
        )
    }
}
