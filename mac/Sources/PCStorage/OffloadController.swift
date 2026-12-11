import AppKit
import Foundation
import PCStorageCore

/// Moves a folder from the Mac to a PC drive and leaves a link in its place, so
/// apps and paths keep working while the Mac's disk gets the space back.
///
/// Order of operations (nothing on the Mac changes until the copy is verified):
/// 1. check the folder is safe to move, 2. copy it to the PC, 3. compare every file,
/// 4. move the original to the Trash (recoverable), 5. put a link where it was.
@MainActor
final class OffloadController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case scanning
        case copying
        case verifying
        case done(String)
        case failed(String)
    }

    @Published var source: URL?
    @Published var sourceProblem: String?
    @Published var sourceBytes: Int64?
    @Published var share: String = ""
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var progress: Offload.Progress?

    let model: AppModel
    private var cancelFlag = CancelFlag()

    init(model: AppModel) {
        self.model = model
        share = model.config.enabledShares.first(where: { model.mountPath(of: $0.name) != nil })?.name ?? ""
    }

    var isBusy: Bool {
        switch phase {
        case .scanning, .copying, .verifying: return true
        default: return false
        }
    }

    private var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    private var linkFolder: URL { LinkFolder.url(name: model.config.linkFolderName) }

    // MARK: Choosing

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = home
        panel.prompt = "Choose"
        panel.message = "Choose a folder to move to the PC. A link stays in its place."
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        select(url)
    }

    func select(_ url: URL) {
        source = url
        sourceBytes = nil
        phase = .idle
        sourceProblem = Offload.validate(source: url, home: home, linkFolder: linkFolder) ?? macOnlyProblem(url)
        guard sourceProblem == nil else { return }
        let path = url.path
        Task {
            let bytes = await Task.detached(priority: .utility) { () -> Int64? in
                (try? Offload.scan(path)).map(Offload.totalBytes)
            }.value
            if self.source == url { self.sourceBytes = bytes }
        }
    }

    /// Checks that need macOS APIs (not covered by the shared rules).
    private func macOnlyProblem(_ url: URL) -> String? {
        let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .volumeIsLocalKey, .volumeURLKey])
        if values?.isUbiquitousItem == true {
            return "This folder is stored in iCloud Drive. Move it out of iCloud first."
        }
        if values?.volumeIsLocal == false {
            return "This folder is already on a network drive."
        }
        let homeVolume = try? home.resourceValues(forKeys: [.volumeURLKey]).volume
        if let volume = values?.volume, let homeVolume, volume != homeVolume {
            return "Only folders on your Mac's own disk can be offloaded."
        }
        return nil
    }

    // MARK: Offloading

    func cancel() { cancelFlag.cancel() }

    func start() async {
        guard let source, sourceProblem == nil, !isBusy else { return }
        guard let mount = model.mountPath(of: share) else {
            phase = .failed("Connect \"\(share)\" first.")
            return
        }
        // The link that replaces the folder points through ~/PC Storage/<drive>, which
        // follows the drive even if macOS mounts it somewhere else next time.
        if !model.config.linkFolderEnabled { model.mutateConfig { $0.linkFolderEnabled = true } }
        model.refreshMounts()

        let macName = Host.current().localizedName ?? "Mac"
        let pathInShare = Offload.pathInShare(for: source, home: home, macName: macName)
        let destination = URL(fileURLWithPath: mount).appendingPathComponent(pathInShare).path
        let linkTarget = linkFolder
            .appendingPathComponent(LinkFolder.linkName(for: share))
            .appendingPathComponent(pathInShare).path
        let sourcePath = source.path

        cancelFlag = CancelFlag()
        let flag = cancelFlag
        phase = .scanning

        // Enough room on the PC?
        let bytes: Int64
        if let known = sourceBytes {
            bytes = known
        } else {
            bytes = await Task.detached { (try? Offload.scan(sourcePath)).map(Offload.totalBytes) ?? 0 }.value
        }
        if let capacity = await Mounter.capacity(path: mount), capacity.free < bytes + 1_073_741_824 {
            phase = .failed("Not enough free space on \"\(share)\".")
            return
        }

        phase = .copying
        let throttle = Throttle(interval: 0.2)
        let copyResult = await Task.detached(priority: .userInitiated) { () -> Result<Int64, Error> in
            do {
                let total = try Offload.copyTree(from: sourcePath, to: destination) { progress in
                    if throttle.shouldFire() {
                        Task { @MainActor in self.progress = progress }
                    }
                    return !flag.isCancelled
                }
                return .success(total)
            } catch {
                return .failure(error)
            }
        }.value
        guard case .success(let copiedBytes) = copyResult else {
            if case .failure(let error) = copyResult { phase = .failed(error.localizedDescription) }
            return
        }

        phase = .verifying
        let problems = await Task.detached(priority: .userInitiated) { () -> [String] in
            (try? Offload.verify(source: sourcePath, copy: destination)) ?? ["Could not read the copy back."]
        }.value
        guard problems.isEmpty else {
            phase = .failed(Offload.Failure.verificationFailed(problems).localizedDescription)
            return
        }

        // Make sure the link we are about to create really leads to the copy.
        let resolved = URL(fileURLWithPath: linkTarget).resolvingSymlinksInPath().path
        guard FileManager.default.fileExists(atPath: resolved) else {
            phase = .failed("The copy is on the PC at \(destination), but the link folder could not reach it, so your folder was left in place.")
            return
        }

        // Swap: original to Trash, link in its place (undo if the link fails).
        let fm = FileManager.default
        var trashed: NSURL?
        do {
            try fm.trashItem(at: source, resultingItemURL: &trashed)
        } catch {
            phase = .failed("Copied to the PC, but the original could not be moved to the Trash: \(error.localizedDescription)")
            return
        }
        do {
            try fm.createSymbolicLink(atPath: sourcePath, withDestinationPath: linkTarget)
        } catch {
            if let trashed = trashed as URL? { try? fm.moveItem(at: trashed, to: source) }
            phase = .failed("Could not create the link, so the original was put back: \(error.localizedDescription)")
            return
        }

        model.mutateConfig {
            $0.offloads.insert(OffloadRecord(originalPath: sourcePath, share: share, pathInShare: pathInShare, bytes: copiedBytes), at: 0)
        }
        let size = ByteCountFormatter.string(fromByteCount: copiedBytes, countStyle: .file)
        phase = .done("Moved \(size) to \"\(share)\". The original is in the Trash: empty the Trash to free the space on your Mac.")
        self.source = nil
        sourceBytes = nil
    }

    // MARK: Bringing a folder back

    func bringBack(_ record: OffloadRecord) async {
        guard !isBusy else { return }
        guard let mount = model.mountPath(of: record.share) else {
            phase = .failed("Connect \"\(record.share)\" first.")
            return
        }
        let fm = FileManager.default
        let remote = URL(fileURLWithPath: mount).appendingPathComponent(record.pathInShare).path
        guard LinkFolder.isSymlink(record.originalPath) else {
            phase = .failed("\(record.originalPath) is no longer a link, so it was not changed.")
            return
        }
        guard fm.fileExists(atPath: remote) else {
            phase = .failed("The folder is not on the PC anymore (\(remote)).")
            return
        }
        let staging = record.originalPath + ".pcstorage-restoring"
        try? fm.removeItem(atPath: staging)

        if let free = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           free < record.bytes + 2_147_483_648 {
            phase = .failed("Not enough free space on the Mac to bring this folder back.")
            return
        }

        cancelFlag = CancelFlag()
        let flag = cancelFlag
        phase = .copying
        let throttle = Throttle(interval: 0.2)
        let copyResult = await Task.detached(priority: .userInitiated) { () -> Error? in
            do {
                try Offload.copyTree(from: remote, to: staging) { progress in
                    if throttle.shouldFire() {
                        Task { @MainActor in self.progress = progress }
                    }
                    return !flag.isCancelled
                }
                return nil
            } catch {
                return error
            }
        }.value
        if let copyResult {
            phase = .failed(copyResult.localizedDescription)
            return
        }

        phase = .verifying
        let problems = await Task.detached { (try? Offload.verify(source: remote, copy: staging)) ?? ["Could not read the copy."] }.value
        guard problems.isEmpty else {
            try? fm.removeItem(atPath: staging)
            phase = .failed(Offload.Failure.verificationFailed(problems).localizedDescription)
            return
        }
        do {
            try fm.removeItem(atPath: record.originalPath)        // removes the link only
            try fm.moveItem(atPath: staging, toPath: record.originalPath)
        } catch {
            phase = .failed("Could not put the folder back: \(error.localizedDescription). The copy is at \(staging).")
            return
        }
        model.mutateConfig { $0.offloads.removeAll { $0.id == record.id } }
        phase = .done("\((record.originalPath as NSString).lastPathComponent) is back on your Mac. The PC copy was kept; delete it from \"\(record.share)\" when you no longer need it.")
    }
}
