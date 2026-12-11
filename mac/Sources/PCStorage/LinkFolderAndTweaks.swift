import AppKit
import Foundation
import ServiceManagement

/// Keeps `~/PC Storage/` (name configurable) filled with one link per PC drive, so
/// the drives live at fixed paths inside your home folder, e.g. `~/PC Storage/Media`,
/// no matter whether macOS mounted them as `/Volumes/Media` or `/Volumes/Media-1`.
///
/// Links (not mounts) are used on purpose: when the PC is offline a link simply
/// does not open, so nothing can be written to the Mac's own disk by mistake.
enum LinkFolder {
    static func url(name: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(name, isDirectory: true)
    }

    static func linkName(for share: String) -> String {
        share.replacingOccurrences(of: "/", with: "-")
    }

    /// The name of the extra link to the PC's Downloads folder.
    static let downloadsLinkName = "PC Downloads"

    struct Link {
        let name: String
        let target: String
        /// False when the target is only a guess (drive not mounted): an existing
        /// link is then left pointing where it was.
        let targetIsCurrent: Bool
    }

    /// Links for the drives plus, optionally, "PC Downloads" (pointing through the
    /// drive's own link, so it follows the drive wherever it is mounted).
    static func links(folderName: String, shares: [(name: String, mountPath: String?)], downloadsShare: String) -> [Link] {
        var result = shares.map {
            Link(name: linkName(for: $0.name), target: $0.mountPath ?? "/Volumes/\($0.name)", targetIsCurrent: $0.mountPath != nil)
        }
        if !downloadsShare.isEmpty, shares.contains(where: { $0.name == downloadsShare }) {
            let target = url(name: folderName).appendingPathComponent(linkName(for: downloadsShare)).appendingPathComponent("Downloads").path
            result.append(Link(name: downloadsLinkName, target: target, targetIsCurrent: true))
        }
        return result
    }

    /// Creates/updates links and removes links that are no longer wanted.
    /// Only ever touches symbolic links that this app created. Returns the new list of managed names.
    static func sync(folderName: String, links: [Link], managed: [String]) -> [String] {
        let fm = FileManager.default
        let folder = url(name: folderName)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return managed
        }

        let wanted = Set(links.map(\.name))
        for name in managed where !wanted.contains(name) {
            let path = folder.appendingPathComponent(name).path
            if isSymlink(path) { try? fm.removeItem(atPath: path) }
        }

        var result: [String] = []
        for link in links {
            let linkPath = folder.appendingPathComponent(link.name).path
            if let existing = try? fm.destinationOfSymbolicLink(atPath: linkPath) {
                if link.targetIsCurrent && existing != link.target {
                    try? fm.removeItem(atPath: linkPath)
                    try? fm.createSymbolicLink(atPath: linkPath, withDestinationPath: link.target)
                }
                result.append(link.name)
            } else if (try? fm.attributesOfItem(atPath: linkPath)) != nil {
                // A real file or folder with this name: it is the user's, leave it alone.
                continue
            } else if (try? fm.createSymbolicLink(atPath: linkPath, withDestinationPath: link.target)) != nil {
                result.append(link.name)
            }
        }
        return result
    }

    static func isSymlink(_ path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }
}

/// Optional Mac-side settings that make network drives behave better.
enum Tweaks {
    struct Failure: LocalizedError { let errorDescription: String? }

    // MARK: .DS_Store files on network drives

    static func isDSStoreDisabled() -> Bool {
        UserDefaults(suiteName: "com.apple.desktopservices")?.bool(forKey: "DSDontWriteNetworkStores") ?? false
    }

    /// Stops Finder from writing `.DS_Store` files onto network drives (faster
    /// folder browsing, no clutter on the PC). Takes effect after logging out and in.
    static func setDSStoreDisabled(_ disabled: Bool) async -> Bool {
        let result = await ProcessRunner.run("/usr/bin/defaults",
                                             ["write", "com.apple.desktopservices", "DSDontWriteNetworkStores", "-bool", disabled ? "true" : "false"])
        return result.status == 0
    }

    // MARK: /etc/nsmb.conf (macOS SMB client settings)

    static let nsmbMarker = "PC Storage for Mac"

    static let nsmbContents = """
    # Written by \(nsmbMarker). Your previous file (if any) is /etc/nsmb.conf.pcstorage-backup
    # Settings: man nsmb.conf, and https://support.apple.com/102010
    [default]
    # Do not insist on SMB packet signing. If the PC requires signing it is still used;
    # if the PC does not, transfers skip the signing overhead (trusted home network).
    signing_required=no
    # If the Mac reaches the PC over both Ethernet and Wi-Fi, prefer the wired link.
    mc_prefer_wired=yes
    """

    static var nsmbApplied: Bool {
        (try? String(contentsOfFile: "/etc/nsmb.conf", encoding: .utf8))?.contains(nsmbMarker) ?? false
    }

    /// Asks for an administrator password (standard macOS dialog) and writes /etc/nsmb.conf.
    @MainActor
    static func applyNsmb() throws {
        let encoded = Data(nsmbContents.utf8).base64EncodedString()
        let script = [
            "if [ -f /etc/nsmb.conf ] && ! grep -q '\(nsmbMarker)' /etc/nsmb.conf && [ ! -f /etc/nsmb.conf.pcstorage-backup ]; then cp /etc/nsmb.conf /etc/nsmb.conf.pcstorage-backup; fi",
            "echo '\(encoded)' | /usr/bin/base64 -D > /etc/nsmb.conf",
            "chmod 644 /etc/nsmb.conf",
        ].joined(separator: "; ")
        try runAsAdministrator(script)
    }

    @MainActor
    static func restoreNsmb() throws {
        try runAsAdministrator("if [ -f /etc/nsmb.conf.pcstorage-backup ]; then mv /etc/nsmb.conf.pcstorage-backup /etc/nsmb.conf; elif grep -q '\(nsmbMarker)' /etc/nsmb.conf; then rm -f /etc/nsmb.conf; fi")
    }

    @MainActor
    private static func runAsAdministrator(_ shell: String) throws {
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escaped)\" with administrator privileges"
        guard let script = NSAppleScript(source: source) else { throw Failure(errorDescription: "Could not prepare the change.") }
        var error: NSDictionary?
        script.executeAndReturnError(&error)
        if let error {
            let message = error[NSAppleScript.errorMessage] as? String ?? "The change was cancelled."
            throw Failure(errorDescription: message)
        }
    }

    // MARK: Open at login

    static var launchAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    static func setLaunchAtLogin(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}
