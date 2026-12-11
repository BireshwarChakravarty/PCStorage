import Foundation

/// A 48-bit Ethernet hardware address, used for Wake-on-LAN.
public struct MACAddress: Equatable, Hashable, CustomStringConvertible {
    public let bytes: [UInt8]

    public init?(bytes: [UInt8]) {
        guard bytes.count == 6 else { return nil }
        self.bytes = bytes
    }

    /// Accepts the usual spellings: `AA-BB-CC-DD-EE-FF` (Windows), `aa:bb:cc:dd:ee:ff`,
    /// `aabb.ccdd.eeff`, `aabbccddeeff`, and macOS `arp` output that drops leading
    /// zeros (`a:b:c:d:e:f`).
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let separators = CharacterSet(charactersIn: ":-")
        let parts = trimmed.components(separatedBy: separators)
        var result: [UInt8] = []

        if parts.count == 6 {
            for part in parts {
                guard (1...2).contains(part.count), let value = UInt8(part, radix: 16) else { return nil }
                result.append(value)
            }
        } else {
            let hex = trimmed.replacingOccurrences(of: ".", with: "")
            guard hex.count == 12, parts.count == 1 else { return nil }
            var index = hex.startIndex
            for _ in 0..<6 {
                let next = hex.index(index, offsetBy: 2)
                guard let value = UInt8(hex[index..<next], radix: 16) else { return nil }
                result.append(value)
                index = next
            }
        }
        guard result.count == 6 else { return nil }
        // All-zero and broadcast addresses are never a real network card.
        if result.allSatisfy({ $0 == 0 }) || result.allSatisfy({ $0 == 0xFF }) { return nil }
        self.bytes = result
    }

    /// `AA:BB:CC:DD:EE:FF`
    public var description: String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// Wake-on-LAN "magic packet": 6 x 0xFF followed by the address 16 times (102 bytes).
    public var magicPacket: [UInt8] {
        var packet = [UInt8](repeating: 0xFF, count: 6)
        for _ in 0..<16 { packet.append(contentsOf: bytes) }
        return packet
    }
}
