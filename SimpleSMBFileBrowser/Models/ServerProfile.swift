import Foundation

/// A saved SMB connection.
///
/// Only non-secret metadata lives here; this struct is persisted to
/// `UserDefaults` via `ServerStore`. The password is held separately in the
/// Keychain, keyed by `id`, so serialising a profile can never leak it.
struct ServerProfile: Identifiable, Hashable, Codable, Sendable {
    let id: UUID
    var name: String
    var host: String
    var port: Int
    var shareName: String
    var username: String
    /// When false, the password is not written to the Keychain and the user is
    /// prompted on each connection attempt.
    var saveCredentials: Bool
    var domain: String
    /// Refuse to connect unless the server encrypts the session (SMB 3).
    var requiresEncryption: Bool

    static let defaultPort = 445

    init(
        id: UUID = UUID(),
        name: String = "",
        host: String = "",
        port: Int = ServerProfile.defaultPort,
        shareName: String = "",
        username: String = "",
        saveCredentials: Bool = true,
        domain: String = "",
        requiresEncryption: Bool = false
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.shareName = shareName
        self.username = username
        self.saveCredentials = saveCredentials
        self.domain = domain
        self.requiresEncryption = requiresEncryption
    }

    /// Written out so profiles saved before `requiresEncryption` existed still
    /// load. A missing key would otherwise fail the whole saved list.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        host = try values.decode(String.self, forKey: .host)
        port = try values.decode(Int.self, forKey: .port)
        shareName = try values.decode(String.self, forKey: .shareName)
        username = try values.decode(String.self, forKey: .username)
        saveCredentials = try values.decode(Bool.self, forKey: .saveCredentials)
        domain = try values.decodeIfPresent(String.self, forKey: .domain) ?? ""
        requiresEncryption = try values.decodeIfPresent(Bool.self, forKey: .requiresEncryption) ?? false
    }
}

extension ServerProfile {
    /// Display name, falling back to the host so a profile is never nameless.
    var displayName: String {
        name.trimmingCharacters(in: .whitespaces).isEmpty ? host : name
    }

    var subtitle: String {
        let hostPart = port == Self.defaultPort ? host : "\(host):\(port)"
        return shareName.isEmpty ? hostPart : "\(hostPart)/\(shareName)"
    }

    private static let invalidHostCharacters = CharacterSet(charactersIn: "/\\?#@ ")

    /// Fills this profile from a pasted address such as
    /// `smb://sam@nas.local:4450/Media` or `\\\\nas\\Media`.
    ///
    /// Returns nil when `text` is just a host name, so ordinary typing is left
    /// alone. A password in the address is ignored on purpose: it would end up
    /// in view in the host field.
    func applying(address text: String) -> ServerProfile? {
        var address = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.hasPrefix("\\\\") {
            address = "smb://" + address.dropFirst(2).replacingOccurrences(of: "\\", with: "/")
        }
        guard address.lowercased().hasPrefix("smb://") else { return nil }
        let encoded = address.replacingOccurrences(of: " ", with: "%20")
        guard let components = URLComponents(string: encoded),
              let host = components.host, !host.isEmpty else { return nil }

        var result = self
        result.host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        result.port = components.port ?? Self.defaultPort
        if let share = components.path.split(separator: "/").first {
            result.shareName = String(share)
        }
        if let user = components.user, !user.isEmpty {
            // "DOMAIN;user" is how smb:// addresses carry a domain.
            let parts = user.split(separator: ";", maxSplits: 1).map(String.init)
            result.username = parts.last ?? user
            if parts.count == 2 { result.domain = parts[0] }
        }
        return result
    }

    /// The `smb://` URL AMSMB2 requires. `SMB2Manager.init` is failable and
    /// rejects anything without an `smb` scheme and a host, so this is the one
    /// place that shape is constructed.
    var smbURL: URL? {
        let trimmedHost = host.trimmingCharacters(in: .whitespaces)
        guard !trimmedHost.isEmpty,
              trimmedHost.rangeOfCharacter(from: Self.invalidHostCharacters) == nil else { return nil }
        var components = URLComponents()
        components.scheme = "smb"
        // A bare IPv6 address needs brackets, or its colons read as a port.
        let isBareIPv6 = trimmedHost.contains(":") && !trimmedHost.hasPrefix("[")
        components.host = isBareIPv6 ? "[\(trimmedHost)]" : trimmedHost
        if port != Self.defaultPort { components.port = port }
        return components.url
    }

    /// Fields the user must supply before a connection can be attempted.
    var validationError: String? {
        if host.trimmingCharacters(in: .whitespaces).isEmpty { return "Host or IP address is required." }
        if shareName.trimmingCharacters(in: .whitespaces).isEmpty { return "Share name is required." }
        if !(1...65535).contains(port) { return "Port must be between 1 and 65535." }
        if smbURL == nil { return "\"\(host)\" is not a valid host name." }
        return nil
    }

    var isValid: Bool { validationError == nil }
}
