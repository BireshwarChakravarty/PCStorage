import Foundation

/// Decides which items in ~/Downloads are finished and may be moved to the PC.
///
/// Browsers write in-progress downloads under temporary names (`.crdownload`,
/// `.part`, Safari's `.download` bundles...). A file is only considered finished
/// when it has a normal name and its size and modification date have not changed
/// between two checks at least `settleSeconds` apart.
public struct DownloadMover {

    /// Suffixes browsers and download tools use while a download is still running.
    public static let inProgressExtensions: Set<String> = [
        "download", "crdownload", "part", "partial", "opdownload", "tmp", "temp",
        "!ut", "aria2", "filepart", "dtapart", "inprogress",
    ]

    public struct Snapshot: Equatable {
        public let size: Int64
        public let modified: Date
        public init(size: Int64, modified: Date) {
            self.size = size
            self.modified = modified
        }
    }

    public var settleSeconds: TimeInterval
    public var minimumBytes: Int64
    private var previous: [String: Snapshot] = [:]

    public init(settleSeconds: TimeInterval = 20, minimumBytes: Int64 = 0) {
        self.settleSeconds = settleSeconds
        self.minimumBytes = minimumBytes
    }

    public static func looksInProgress(_ name: String) -> Bool {
        if name.hasPrefix(".") { return true }                       // hidden / temporary
        if name.hasPrefix("~$") { return true }                      // Office lock files
        let ext = (name as NSString).pathExtension.lowercased()
        return inProgressExtensions.contains(ext)
    }

    /// Feed the current regular files in the folder (name -> snapshot); returns the
    /// names that are ready to move now.
    public mutating func ready(current: [String: Snapshot], now: Date = Date()) -> [String] {
        defer { previous = current }
        var result: [String] = []
        for (name, snap) in current {
            guard !Self.looksInProgress(name), snap.size >= max(1, minimumBytes) else { continue }
            guard let before = previous[name], before == snap else { continue }   // must be unchanged since last check
            guard now.timeIntervalSince(snap.modified) >= settleSeconds else { continue }
            result.append(name)
        }
        return result.sorted()
    }

    /// `name`, or `name 2.ext`, `name 3.ext`... whichever does not exist yet.
    public static func uniqueName(_ name: String, exists: (String) -> Bool) -> String {
        guard exists(name) else { return name }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            if !exists(candidate) { return candidate }
            n += 1
        }
    }
}
