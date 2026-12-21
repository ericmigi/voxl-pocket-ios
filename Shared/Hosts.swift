import Foundation
import Security

struct Host: Codable, Equatable {
    var name: String
    var url: String
}

/// Saved hosts. The list lives in UserDefaults, each host's password in the Keychain
/// (keyed by URL). First run can be seeded from the launch environment (VOXL_URL,
/// VOXL_PASSWORD) so a password never has to be typed or shown.
enum Hosts {
    static var all: [Host] {
        get {
            UserDefaults.standard.data(forKey: "hosts").flatMap { try? JSONDecoder().decode([Host].self, from: $0) } ?? []
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "hosts") }
    }

    static func seedFromEnvironment() {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["VOXL_URL"].flatMap(normalize) else { return }
        if !all.contains(where: { $0.url == url }) { all.append(Host(name: URL(string: url)?.host ?? url, url: url)) }
        if let p = env["VOXL_PASSWORD"], !p.isEmpty { setPassword(p, for: url) }
    }

    /// "mac.ts.net:6901" or "https://mac.ts.net" -> "wss://mac.ts.net:6901/ws". Nil if unusable.
    static func normalize(_ s: String) -> String? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.contains("://") { t = "wss://" + t }
        // A password belongs in the Keychain, never in a stored, displayed URL.
        guard var c = URLComponents(string: t), c.host?.isEmpty == false, c.user == nil, c.password == nil
        else { return nil }
        switch c.scheme?.lowercased() {
        case "https", "wss": c.scheme = "wss"
        // iOS allows unencrypted connections only on the local network (ATS).
        case "http", "ws":
            guard isLocal(c.host!) else { return nil }
            c.scheme = "ws"
        default: return nil
        }
        if c.path.isEmpty || c.path == "/" { c.path = "/ws" }
        return c.string
    }

    /// An IP address, a .local name or a single-label name ("my-mac").
    static func isLocal(_ host: String) -> Bool {
        let h = host.lowercased()
        return !h.contains(".") || h.hasSuffix(".local") || h.contains(":") || h.allSatisfy { $0.isNumber || $0 == "." }
    }

    static let privacyURL = URL(string: "https://github.com/ericmigi/voxl-pocket-ios#privacy")!

    static func password(for url: String) -> String? { keychain("pw:" + url) }
    static func setPassword(_ pw: String?, for url: String) { setKeychain("pw:" + url, pw) }

    #if os(macOS)
    private static let service = "com.ericmigi.VoxlMac" // the login keychain is shared by every app
    #else
    private static let service = "voxl"
    #endif

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func keychain(_ account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// Updated in place where it exists, so the item keeps its access settings (on macOS,
    /// which apps may read it without asking).
    private static func setKeychain(_ account: String, _ value: String?) {
        guard let v = value, !v.isEmpty else { SecItemDelete(query(account) as CFDictionary); return }
        let attrs: [String: Any] = [kSecValueData as String: Data(v.utf8),
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        var status = SecItemUpdate(query(account) as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(account).merging(attrs) { $1 } as CFDictionary, nil)
        }
        if status != errSecSuccess { NSLog("voxl: saving the password failed (%d)", status) }
    }
}
