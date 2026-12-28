import Foundation
import Security

struct ServerPassword {
    let account: String

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: "Transfusion saved servers",
         kSecAttrAccount: account]
    }

    func read() -> Data? {
        var request = query
        request[kSecReturnData] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess else { return nil }
        return value as? Data
    }

    func store(_ password: Data) throws {
        var item = query
        item[kSecValueData] = password
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query as CFDictionary, [kSecValueData: password] as CFDictionary)
        }
        guard status == errSecSuccess else { throw Problem("Couldn’t save the password in Keychain.") }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Problem("Couldn’t remove the password from Keychain.")
        }
    }
}
