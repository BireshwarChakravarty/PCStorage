import Foundation

/// One shared drive on the PC.
public struct ShareConfig: Codable, Equatable, Hashable, Identifiable {
    public var name: String
    public var enabled: Bool
    public var id: String { name }

    public init(name: String, enabled: Bool = true) {
        self.name = name
        self.enabled = enabled
    }
}

/// A folder that was moved from the Mac to the PC and replaced by a link.
public struct OffloadRecord: Codable, Equatable, Identifiable {
    public var id: UUID
    /// Where the folder used to be on the Mac (now a symbolic link).
    public var originalPath: String
    /// Share the data lives on.
    public var share: String
    /// Path inside the share, e.g. `Offloaded from Mac/Movies/Old Projects`.
    public var pathInShare: String
    public var bytes: Int64
    public var date: Date

    public init(id: UUID = UUID(), originalPath: String, share: String, pathInShare: String, bytes: Int64, date: Date = Date()) {
        self.id = id
        self.originalPath = originalPath
        self.share = share
        self.pathInShare = pathInShare
        self.bytes = bytes
        self.date = date
    }
}

/// Everything the app remembers (the password lives in the Keychain, not here).
public struct AppConfig: Codable, Equatable {
    public var host: String = ""
    public var username: String = ""
    public var macAddress: String = ""
    public var lastKnownIPv4: String = ""
    public var shares: [ShareConfig] = []

    /// Connect the enabled drives when the app starts.
    public var autoMount: Bool = true
    /// Reconnect after the Mac wakes up, the network changes, or a drive drops.
    public var autoReconnect: Bool = true
    /// Send Wake-on-LAN when the PC is asleep and the drives are needed.
    public var wakeOnConnect: Bool = true
    /// Keep a "PC Storage" folder in the home folder with a link to each drive.
    public var linkFolderEnabled: Bool = true
    public var linkFolderName: String = "PC Storage"
    /// Names of links this app created in the link folder (so it never touches anything else).
    public var managedLinks: [String] = []
    public var offloads: [OffloadRecord] = []

    /// PC drive holding the "Downloads" folder ("" = feature off). It shows up as
    /// `~/PC Storage/PC Downloads`, ready to pick as a browser's download location.
    public var downloadsShare: String = ""
    /// Move finished downloads from ~/Downloads to the PC automatically.
    public var autoMoveDownloads: Bool = false
    /// Only move downloads at least this big (0 = everything).
    public var autoMoveMinimumMB: Int = 0

    public init() {}

    public var isConfigured: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty && !username.trimmingCharacters(in: .whitespaces).isEmpty
    }

    public var enabledShares: [ShareConfig] { shares.filter(\.enabled) }

    // Decoding tolerates missing keys so older config files keep working.
    private enum CodingKeys: String, CodingKey {
        case host, username, macAddress, lastKnownIPv4, shares, autoMount, autoReconnect,
             wakeOnConnect, linkFolderEnabled, linkFolderName, managedLinks, offloads,
             downloadsShare, autoMoveDownloads, autoMoveMinimumMB
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppConfig.defaults
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? d.host
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? d.username
        macAddress = try c.decodeIfPresent(String.self, forKey: .macAddress) ?? d.macAddress
        lastKnownIPv4 = try c.decodeIfPresent(String.self, forKey: .lastKnownIPv4) ?? d.lastKnownIPv4
        shares = try c.decodeIfPresent([ShareConfig].self, forKey: .shares) ?? d.shares
        autoMount = try c.decodeIfPresent(Bool.self, forKey: .autoMount) ?? d.autoMount
        autoReconnect = try c.decodeIfPresent(Bool.self, forKey: .autoReconnect) ?? d.autoReconnect
        wakeOnConnect = try c.decodeIfPresent(Bool.self, forKey: .wakeOnConnect) ?? d.wakeOnConnect
        linkFolderEnabled = try c.decodeIfPresent(Bool.self, forKey: .linkFolderEnabled) ?? d.linkFolderEnabled
        linkFolderName = try c.decodeIfPresent(String.self, forKey: .linkFolderName) ?? d.linkFolderName
        managedLinks = try c.decodeIfPresent([String].self, forKey: .managedLinks) ?? d.managedLinks
        offloads = try c.decodeIfPresent([OffloadRecord].self, forKey: .offloads) ?? d.offloads
        downloadsShare = try c.decodeIfPresent(String.self, forKey: .downloadsShare) ?? d.downloadsShare
        autoMoveDownloads = try c.decodeIfPresent(Bool.self, forKey: .autoMoveDownloads) ?? d.autoMoveDownloads
        autoMoveMinimumMB = try c.decodeIfPresent(Int.self, forKey: .autoMoveMinimumMB) ?? d.autoMoveMinimumMB
    }

    public static let defaults = AppConfig()
}

/// Reads and writes the config as JSON (by default in
/// `~/Library/Application Support/PCStorage/config.json`).
public struct ConfigStore {
    public let url: URL

    public init(url: URL) { self.url = url }

    public static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("PCStorage", isDirectory: true).appendingPathComponent("config.json")
    }

    public func load() -> AppConfig {
        guard let data = try? Data(contentsOf: url) else { return AppConfig() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(AppConfig.self, from: data)) ?? AppConfig()
    }

    public func save(_ config: AppConfig) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(config).write(to: url, options: .atomic)
    }
}
