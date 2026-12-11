import Foundation

/// Parsers for the output of macOS command-line tools the app relies on.
public enum Parsers {

    /// Parses `smbutil view //user@host` output and returns the names of the
    /// disk shares, skipping administrative/hidden shares (names ending in `$`).
    ///
    /// Example input:
    /// ```
    /// Share                                           Type    Comments
    /// -------------------------------
    /// IPC$                                            Pipe    Remote IPC
    /// Media                                           Disk    PC Storage for Mac
    /// My Games                                        Disk
    ///
    /// 3 shares listed
    /// ```
    public static func diskShares(fromSmbutilView output: String) -> [String] {
        var shares: [String] = []
        var seenSeparator = false
        let typePattern = try! NSRegularExpression(
            pattern: #"^(.+?)\s{2,}(Disk|Pipe|Printer|Device|Unknown|Special)\b"#,
            options: [.caseInsensitive]
        )
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r"))
            if line.isEmpty { continue }
            if line.hasPrefix("---") { seenSeparator = true; continue }
            if !seenSeparator { continue }
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            guard let match = typePattern.firstMatch(in: line, options: [], range: range),
                  let nameRange = Range(match.range(at: 1), in: line),
                  let typeRange = Range(match.range(at: 2), in: line) else { continue }
            let name = String(line[nameRange]).trimmingCharacters(in: .whitespaces)
            let type = String(line[typeRange]).lowercased()
            guard type == "disk", !name.hasSuffix("$"), !name.isEmpty else { continue }
            if !shares.contains(name) { shares.append(name) }
        }
        return shares
    }

    /// Parses `arp -n <ip>` output, e.g.
    /// `? (192.168.1.20) at a4:bb:6d:1:2:3 on en0 ifscope [ethernet]`.
    public static func macAddress(fromArp output: String, ip: String) -> MACAddress? {
        for line in output.components(separatedBy: .newlines) where line.contains("(\(ip))") {
            guard let atRange = line.range(of: " at ") else { continue }
            let rest = line[atRange.upperBound...]
            let token = rest.split(separator: " ").first.map(String.init) ?? ""
            if let mac = MACAddress(token) { return mac }
        }
        return nil
    }

    /// Splits a mounted SMB volume's "mounted from" string, as reported by
    /// `getmntinfo`/`mount`, e.g. `//macstorage@DESKTOP-1._smb._tcp.local/My%20Media`
    /// or `//WORKGROUP;user@192.168.1.20/Games`.
    public static func smbMountSource(_ from: String) -> (user: String?, host: String, share: String)? {
        guard from.hasPrefix("//") else { return nil }
        var rest = String(from.dropFirst(2))
        var user: String?
        if let at = rest.lastIndex(of: "@"), let slash = rest.firstIndex(of: "/"), at < slash {
            var userPart = String(rest[..<at])
            if let semicolon = userPart.lastIndex(of: ";") { userPart = String(userPart[userPart.index(after: semicolon)...]) }
            if let colon = userPart.firstIndex(of: ":") { userPart = String(userPart[..<colon]) }
            user = userPart.removingPercentEncoding ?? userPart
            rest = String(rest[rest.index(after: at)...])
        }
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let host = String(rest[..<slash])
        var share = String(rest[rest.index(after: slash)...])
        if let nextSlash = share.firstIndex(of: "/") { share = String(share[..<nextSlash]) }
        share = share.removingPercentEncoding ?? share
        guard !host.isEmpty, !share.isEmpty else { return nil }
        return (user, host, share)
    }
}
