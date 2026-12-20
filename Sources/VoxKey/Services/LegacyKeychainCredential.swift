import Foundation
import Security

// Read-only compatibility path for credentials created before VoxKey switched to local storage.
enum LegacyKeychainCredential {
  private static let service = "com.geekmai.VoxKey"

  static func read(_ account: String) throws -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess else { throw LegacyKeychainError.readFailure(status) }
    guard let data = result as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }

  static func delete(_ account: String) throws {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw LegacyKeychainError.deleteFailure(status)
    }
  }
}

private enum LegacyKeychainError: LocalizedError {
  case readFailure(OSStatus)
  case deleteFailure(OSStatus)

  var errorDescription: String? {
    switch self {
    case .readFailure(let status):
      SecCopyErrorMessageString(status, nil) as String? ?? "无法读取旧钥匙串密钥（\(status)）"
    case .deleteFailure(let status):
      SecCopyErrorMessageString(status, nil) as String? ?? "旧密钥迁移后无法从钥匙串删除（\(status)）"
    }
  }
}
