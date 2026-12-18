import Foundation
import Security

public enum SecretSlot: String, CaseIterable, Sendable {
    case anthropic = "anthropic_api_key"
    case openai = "openai_api_key"
    case gemini = "gemini_api_key"
    case openrouter = "openrouter_api_key"
    case deepseek = "deepseek_api_key"
    case ollama = "ollama_api_key"
    case custom = "custom_api_key"
    case vla = "vla_api_key"

    public var envVarName: String {
        switch self {
        case .anthropic: return "ANTHROPIC_API_KEY"
        case .openai: return "OPENAI_API_KEY"
        case .gemini: return "GEMINI_API_KEY"
        case .openrouter: return "OPENROUTER_API_KEY"
        case .deepseek: return "DEEPSEEK_API_KEY"
        case .ollama: return "OLLAMA_API_KEY"
        case .custom: return "OPENAI_COMPATIBLE_API_KEY"
        case .vla: return "GLIDER_POINTER_KEY"
        }
    }
}

public enum KeychainStore {
    private static let service = "dev.rohit.Glider.keys"

    public static func save(_ value: String, for slot: SecretSlot) -> Bool {
        saveWithStatus(value, for: slot).ok
    }

    /// Atomically update existing Keychain entry via SecItemUpdate so a failure never deletes a working key.
    public static func saveWithStatus(_ value: String, for slot: SecretSlot) -> (ok: Bool, status: OSStatus) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return deleteWithStatus(slot)
        }
        let encoded = Data(trimmed.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: slot.rawValue
        ]
        let attrsToUpdate: [String: Any] = [
            kSecValueData as String: encoded
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attrsToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return (true, errSecSuccess)
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = encoded
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            return (addStatus == errSecSuccess, addStatus)
        }
        return (false, updateStatus)
    }

    public static func load(_ slot: SecretSlot) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: slot.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            let str = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !str.isEmpty { return str }
        }
        // Fallback to process environment variable for CLI and headless runs.
        if let env = ProcessInfo.processInfo.environment[slot.envVarName]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        return nil
    }

    public static func loadAllNonEmptySecrets() -> [String] {
        var out: [String] = []
        for slot in SecretSlot.allCases {
            if let v = load(slot), v.count >= 6 {
                out.append(v)
            }
        }
        return out
    }

    @discardableResult
    public static func delete(_ slot: SecretSlot) -> Bool {
        deleteWithStatus(slot).ok
    }

    public static func deleteWithStatus(_ slot: SecretSlot) -> (ok: Bool, status: OSStatus) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: slot.rawValue
        ]
        let status = SecItemDelete(query as CFDictionary)
        let ok = (status == errSecSuccess || status == errSecItemNotFound)
        return (ok, status)
    }
}
