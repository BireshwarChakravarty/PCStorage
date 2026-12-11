import Foundation

/// Rules and file operations for "offloading" a folder from the Mac to the PC:
/// copy it to a PC drive, verify the copy, then (in the app) move the original to
/// the Trash and leave a link in its place so every path keeps working.
public enum Offload {

    public enum Failure: LocalizedError, Equatable {
        case notAllowed(String)
        case destinationExists(String)
        case cancelled
        case verificationFailed([String])

        public var errorDescription: String? {
            switch self {
            case .notAllowed(let why): return why
            case .destinationExists(let path): return "Something named \"\((path as NSString).lastPathComponent)\" already exists on the PC drive at \(path)."
            case .cancelled: return "Cancelled. Nothing on your Mac was changed."
            case .verificationFailed(let problems):
                return "The copy on the PC does not match the original, so nothing on your Mac was changed:\n" + problems.prefix(5).joined(separator: "\n")
            }
        }
    }

    /// Bundles/packages that must stay on a local disk (Apple does not support them on network volumes).
    public static let localOnlyExtensions: Set<String> = [
        "app", "photoslibrary", "photolibrary", "migratedphotolibrary", "aplibrary",
        "musiclibrary", "tvlibrary", "imovielibrary", "theater", "fcpbundle", "photobooth",
    ]

    /// Libraries whose databases can be corrupted on a network volume; a folder that
    /// contains one is refused. (Apps inside a folder are fine to move.)
    public static let libraryExtensions: Set<String> = localOnlyExtensions.subtracting(["app"])

    /// Top-level folders in the home folder that must never be replaced wholesale
    /// (sub-folders inside them are fine).
    public static let protectedHomeChildren: Set<String> = [
        "Applications", "Desktop", "Documents", "Downloads", "Library", "Movies",
        "Music", "Pictures", "Public", "Sites", "iCloud Drive (Archive)",
    ]

    /// Returns `nil` if the folder may be offloaded, otherwise a human-readable reason.
    public static func validate(source: URL, home: URL, linkFolder: URL?) -> String? {
        let fm = FileManager.default
        let path = source.standardizedFileURL.path
        let homePath = home.standardizedFileURL.path

        guard let attrs = try? fm.attributesOfItem(atPath: path) else {
            return "The folder could not be found."
        }
        let type = attrs[.type] as? FileAttributeType
        if type == .typeSymbolicLink { return "This is already a link (perhaps it was offloaded before)." }
        guard type == .typeDirectory else { return "Only folders can be offloaded." }

        guard path.hasPrefix(homePath + "/") else {
            return "Only folders inside your home folder can be offloaded."
        }
        let relative = String(path.dropFirst(homePath.count + 1))
        let components = relative.split(separator: "/").map(String.init)
        guard let first = components.first else { return "Your home folder itself cannot be offloaded." }

        if components.contains(where: { $0.hasPrefix(".") }) {
            return "Hidden and system folders cannot be offloaded."
        }
        if first == "Library" { return "Folders inside Library hold app data and must stay on the Mac." }
        if components.count == 1 && protectedHomeChildren.contains(first) {
            return "\"\(first)\" itself must stay on the Mac. You can offload folders inside it."
        }
        for component in components {
            let ext = (component as NSString).pathExtension.lowercased()
            if localOnlyExtensions.contains(ext) {
                return "\"\(component)\" is an app or library package that must stay on a local disk."
            }
        }
        // The real location must equal the path (no linked parent folders).
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if resolved != path && resolved != "/private" + path {
            return "This folder is inside a link; choose the real folder instead."
        }
        if let link = linkFolder?.standardizedFileURL.path {
            if path == link || path.hasPrefix(link + "/") { return "This folder is already on the PC." }
            if link.hasPrefix(path + "/") { return "This folder contains your \"\((link as NSString).lastPathComponent)\" folder." }
        }
        if containsLocalOnlyPackage(path) {
            return "This folder contains a Photos, Music, TV, iMovie or Final Cut library, which must stay on a local disk."
        }
        return nil
    }

    private static func containsLocalOnlyPackage(_ root: String) -> Bool {
        guard let enumerator = FileManager.default.enumerator(atPath: root) else { return false }
        var checked = 0
        while let rel = enumerator.nextObject() as? String {
            checked += 1
            if checked > 200_000 { break }
            let ext = (rel as NSString).pathExtension.lowercased()
            if !ext.isEmpty && libraryExtensions.contains(ext) { return true }
        }
        return false
    }

    // MARK: - Scanning

    public enum EntryKind: Equatable { case file, directory, symlink, other }

    public struct Entry: Equatable {
        public let kind: EntryKind
        public let size: Int64
    }

    /// Names never copied or compared (Finder view settings).
    static let ignoredNames: Set<String> = [".DS_Store"]

    /// All entries under `root`, keyed by path relative to `root`, in parent-before-child order.
    public static func scan(_ root: String) throws -> [(String, Entry)] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: root) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: root])
        }
        var result: [(String, Entry)] = []
        while let rel = enumerator.nextObject() as? String {
            if ignoredNames.contains((rel as NSString).lastPathComponent) { continue }
            let attrs = try fm.attributesOfItem(atPath: (root as NSString).appendingPathComponent(rel))
            let type = attrs[.type] as? FileAttributeType
            let kind: EntryKind
            switch type {
            case .typeDirectory?: kind = .directory
            case .typeSymbolicLink?: kind = .symlink
            case .typeRegular?: kind = .file
            default: kind = .other
            }
            let size = kind == .file ? ((attrs[.size] as? NSNumber)?.int64Value ?? 0) : 0
            result.append((rel, Entry(kind: kind, size: size)))
        }
        return result
    }

    public static func totalBytes(_ entries: [(String, Entry)]) -> Int64 {
        entries.reduce(0) { $0 + $1.1.size }
    }

    // MARK: - Copy & verify

    public struct Progress {
        public var copiedBytes: Int64
        public var totalBytes: Int64
        public var copiedFiles: Int
        public var totalFiles: Int
        public var currentItem: String

        public var fraction: Double { totalBytes > 0 ? min(1, Double(copiedBytes) / Double(totalBytes)) : 0 }
    }

    /// Copies the folder tree `source` to `destination` (which must not exist yet).
    /// `progress` is called after each file; return `false` from it to cancel.
    /// On cancel or error the partial copy at `destination` is removed.
    @discardableResult
    public static func copyTree(from source: String, to destination: String,
                                progress: (Progress) -> Bool) throws -> Int64 {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination) { throw Failure.destinationExists(destination) }
        let entries = try scan(source)
        let files = entries.filter { $0.1.kind == .file }
        var state = Progress(copiedBytes: 0, totalBytes: totalBytes(entries), copiedFiles: 0,
                             totalFiles: files.count, currentItem: "")
        do {
            try fm.createDirectory(atPath: destination, withIntermediateDirectories: true)
            for (rel, entry) in entries {
                let src = (source as NSString).appendingPathComponent(rel)
                let dst = (destination as NSString).appendingPathComponent(rel)
                switch entry.kind {
                case .directory:
                    try fm.createDirectory(atPath: dst, withIntermediateDirectories: true)
                case .symlink:
                    let target = try fm.destinationOfSymbolicLink(atPath: src)
                    try fm.createSymbolicLink(atPath: dst, withDestinationPath: target)
                case .file:
                    state.currentItem = rel
                    if !progress(state) { throw Failure.cancelled }
                    try fm.copyItem(atPath: src, toPath: dst)
                    state.copiedBytes += entry.size
                    state.copiedFiles += 1
                case .other:
                    continue // sockets, devices: nothing sensible to copy
                }
            }
            state.currentItem = ""
            if !progress(state) { throw Failure.cancelled }
        } catch {
            try? fm.removeItem(atPath: destination)
            throw error
        }
        return state.totalBytes
    }

    /// Compares two trees: every file, folder and link in `source` must exist in
    /// `copy` with the same kind and (for files) the same size. Returns the problems.
    public static func verify(source: String, copy: String) throws -> [String] {
        let original = try scan(source)
        let copied = Dictionary(try scan(copy), uniquingKeysWith: { first, _ in first })
        var problems: [String] = []
        for (rel, entry) in original where entry.kind != .other {
            guard let other = copied[rel] else { problems.append("Missing on PC: \(rel)"); continue }
            if other.kind != entry.kind { problems.append("Different type: \(rel)"); continue }
            if entry.kind == .file && other.size != entry.size {
                problems.append("Different size: \(rel) (\(entry.size) vs \(other.size) bytes)")
            }
            if problems.count >= 50 { break }
        }
        return problems
    }

    /// Where on the share an offloaded folder goes:
    /// `Offloaded from <Mac name>/<path relative to home>`.
    public static func pathInShare(for source: URL, home: URL, macName: String) -> String {
        let path = source.standardizedFileURL.path
        let homePath = home.standardizedFileURL.path
        let relative = path.hasPrefix(homePath + "/") ? String(path.dropFirst(homePath.count + 1)) : source.lastPathComponent
        let safeMac = macName.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return "Offloaded from \(safeMac)/\(relative)"
    }
}
