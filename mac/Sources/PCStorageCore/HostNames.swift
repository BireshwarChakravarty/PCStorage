import Foundation

/// Helpers for turning what the user typed (a PC name, a `.local` name, a Bonjour
/// service name or an IP address) into addresses to try, and for recognising the
/// PC again in a mounted volume's source string.
public enum HostNames {

    public static func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard let value = Int(part), (0...255).contains(value), !part.isEmpty, part.count <= 3 else { return false }
            return true
        }
    }

    /// Lower-cased name without `._smb._tcp.local`, `.local` or a trailing dot,
    /// so `DESKTOP-1`, `desktop-1.local` and `DESKTOP-1._smb._tcp.local` all match.
    public static func normalize(_ host: String) -> String {
        var h = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while h.hasSuffix(".") { h.removeLast() }
        for suffix in ["._smb._tcp.local", ".local"] where h.hasSuffix(suffix) {
            h.removeLast(suffix.count)
        }
        return h
    }

    /// Ordered list of addresses to try when connecting.
    /// - A bare PC name (`DESKTOP-1`) is tried as `DESKTOP-1.local` (Bonjour/mDNS) first,
    ///   then as typed (the router's DNS often knows DHCP names), then as a Bonjour
    ///   service name (`DESKTOP-1._smb._tcp.local`, for when the advertised name differs
    ///   from the host name).
    /// - The last IP address that worked is tried last, as a fallback.
    public static func candidates(host: String, lastKnownIPv4: String?) -> [String] {
        var result: [String] = []
        func add(_ value: String) {
            let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !v.isEmpty, !result.contains(where: { $0.caseInsensitiveCompare(v) == .orderedSame }) else { return }
            result.append(v)
        }
        let typed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if isIPv4(typed) || typed.contains(".") || typed.contains(":") {
            add(typed)
        } else if !typed.isEmpty {
            if typed.contains(" ") {
                // A Bonjour instance name with spaces is not a valid host name.
                add("\(typed)._smb._tcp.local")
            } else {
                add("\(typed).local")
                add(typed)
                add("\(typed)._smb._tcp.local")
            }
        }
        if let ip = lastKnownIPv4, isIPv4(ip) { add(ip) }
        return result
    }

    /// True for `Name._smb._tcp.local`, which must be resolved as a Bonjour service.
    public static func isBonjourServiceName(_ host: String) -> Bool {
        host.lowercased().hasSuffix("._smb._tcp.local")
    }

    /// The instance part of `Name._smb._tcp.local`.
    public static func bonjourInstance(_ host: String) -> String {
        guard isBonjourServiceName(host) else { return host }
        return String(host.dropLast("._smb._tcp.local".count))
    }

    /// The set of normalised identifiers that mean "this PC".
    public static func identifiers(host: String, lastKnownIPv4: String?) -> Set<String> {
        var set: Set<String> = []
        let typed = normalize(host)
        if !typed.isEmpty { set.insert(typed) }
        if let ip = lastKnownIPv4, isIPv4(ip) { set.insert(ip) }
        return set
    }

    /// Percent-encodes a user name or password for use inside an `smb://` or
    /// `//user:pass@host` URL authority.
    public static func encodeUserInfo(_ text: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    /// `smb://host/Share%20Name` (credentials are passed separately to NetFS).
    public static func smbURL(host: String, share: String) -> URL? {
        var components = URLComponents()
        components.scheme = "smb"
        components.host = host
        components.path = "/" + share
        return components.url
    }
}
