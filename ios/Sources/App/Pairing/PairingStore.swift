import Combine
import Foundation
import Security
import GalleryCore

struct Pairing: Codable, Equatable {
    var name: String
    var endpoint: LocalEndpoint
    var fingerprint: String
}

enum PairingStoreError: LocalizedError {
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .keychain(let status):
            return "The iPhone's keychain refused to keep the pairing (error \(status))."
        }
    }
}

/// One paired PC at a time. The token is a secret and lives in the keychain, on this device only;
/// the rest is not and lives in the app's preferences.
@MainActor
final class PairingStore: ObservableObject {
    @Published private(set) var pairing: Pairing?

    private static let defaultsKey = "pcHelper.pairing"
    private static let service = "com.kaichuan.losslessgallery.helper"
    private static let account = "token"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // A pairing without its token is useless, and one that fails to decode may point anywhere.
        if let data = defaults.data(forKey: Self.defaultsKey),
           let stored = try? JSONDecoder().decode(Pairing.self, from: data),
           Self.readToken() != nil {
            pairing = stored
        }
    }

    func save(_ pairing: Pairing, token: String) throws {
        try Self.writeToken(token)
        defaults.set(try JSONEncoder().encode(pairing), forKey: Self.defaultsKey)
        self.pairing = pairing
    }

    func forget() {
        defaults.removeObject(forKey: Self.defaultsKey)
        Self.deleteToken()
        pairing = nil
    }

    /// A fresh client for the paired PC, or nil when there is none.
    func client() -> HelperClient? {
        guard let pairing, let token = Self.readToken() else { return nil }
        return HelperClient(pairing: pairing, token: token)
    }

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }

    private static func readToken() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func writeToken(_ token: String) throws {
        deleteToken()
        var item = baseQuery
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw PairingStoreError.keychain(status) }
    }

    private static func deleteToken() {
        _ = SecItemDelete(baseQuery as CFDictionary)
    }
}
