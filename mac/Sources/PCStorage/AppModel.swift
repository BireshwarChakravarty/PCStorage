import AppKit
import Foundation
import Network
import PCStorageCore

enum ServerState: Equatable {
    case notConfigured
    case unknown
    case checking
    case waking
    case online(String)
    case offline
}

enum ShareState: Equatable {
    case disconnected
    case connecting
    case connected(path: String)
    case failed(String)
}

struct Capacity: Equatable {
    let free: Int64
    let total: Int64
    var used: Int64 { max(0, total - free) }
}

enum ConnectReason {
    case launch, macWoke, network, timer, user
}

/// The app's brain: knows the configuration, which drives are connected, and keeps
/// them connected (at launch, after sleep, after network changes, and on a timer).
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published private(set) var config: AppConfig
    @Published private(set) var server: ServerState = .unknown
    @Published private(set) var shares: [String: ShareState] = [:]
    @Published private(set) var capacities: [String: Capacity] = [:]
    @Published private(set) var isConnecting = false
    /// Last thing worth telling the user (an error or a hint).
    @Published var message: String?
    /// Recent automatic download moves, newest first.
    @Published private(set) var downloadLog: [String] = []

    private let store = ConfigStore(url: ConfigStore.defaultURL())
    private var timer: Timer?
    private var pathMonitor: NWPathMonitor?
    private var lastPathSatisfied: Bool?
    private var observers: [NSObjectProtocol] = []
    private var nextAutomaticAttempt = Date.distantPast
    private var failedAutomaticAttempts = 0
    private var staleCounts: [String: Int] = [:]
    /// Drives the user disconnected by hand; not reconnected automatically until they ask.
    private var manuallyDisconnected: Set<String> = []
    private var downloadMover = DownloadMover()
    private var isMovingDownloads = false
    private var started = false

    init() {
        config = store.load()
        server = config.isConfigured ? .unknown : .notConfigured
    }

    // MARK: - Lifecycle

    func start() {
        guard !started else { return }
        started = true
        refreshMounts()
        startMonitoring()
        if config.isConfigured && config.autoMount {
            Task { await connectAll(reason: .launch) }
        }
    }

    private func startMonitoring() {
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }

        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                // Give Wi-Fi/Ethernet a moment to come back after wake.
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard let self, self.config.autoReconnect else { return }
                self.nextAutomaticAttempt = .distantPast
                await self.connectAll(reason: .macWoke)
            }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshMounts() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshMounts() }
        })

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor in self?.networkChanged(satisfied: satisfied) }
        }
        monitor.start(queue: .global(qos: .utility))
        pathMonitor = monitor
    }

    private func networkChanged(satisfied: Bool) {
        let wasSatisfied = lastPathSatisfied
        lastPathSatisfied = satisfied
        guard satisfied, wasSatisfied == false, config.autoReconnect else { return }
        nextAutomaticAttempt = .distantPast
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await connectAll(reason: .network)
        }
    }

    /// Runs every 30 seconds.
    private func tick() async {
        refreshMounts()
        await refreshCapacities()
        if config.autoMoveDownloads {
            await moveFinishedDownloads()
        } else if !config.downloadsShare.isEmpty {
            await prepareDownloadsFolder()   // keeps "PC Downloads" pointing at a real folder
        }
        guard config.isConfigured, config.autoReconnect, !isConnecting, Date() >= nextAutomaticAttempt else { return }
        let missing = config.enabledShares.filter { mountPath(of: $0.name) == nil && !manuallyDisconnected.contains($0.name) }
        if !missing.isEmpty {
            await connectAll(reason: .timer)
        }
    }

    // MARK: - Configuration

    func apply(config newConfig: AppConfig) {
        let removed = Set(config.shares.map(\.name)).subtracting(newConfig.shares.map(\.name))
        config = newConfig
        persist()
        server = config.isConfigured ? .unknown : .notConfigured
        for name in removed { shares[name] = nil; capacities[name] = nil }
        manuallyDisconnected.removeAll()
        nextAutomaticAttempt = .distantPast
        failedAutomaticAttempts = 0
        downloadMover = DownloadMover(minimumBytes: Int64(max(0, config.autoMoveMinimumMB)) * 1_048_576)
        refreshMounts()
    }

    func mutateConfig(_ change: (inout AppConfig) -> Void) {
        var copy = config
        change(&copy)
        guard copy != config else { return }
        config = copy
        persist()
    }

    private func persist() {
        do { try store.save(config) } catch { message = "Could not save settings: \(error.localizedDescription)" }
    }

    // MARK: - State

    func mountPath(of share: String) -> String? {
        if case .connected(let path)? = shares[share] { return path }
        return nil
    }

    var connectedCount: Int { config.enabledShares.filter { mountPath(of: $0.name) != nil }.count }

    /// SF Symbol for the menu bar.
    var statusSymbol: String {
        guard config.isConfigured else { return "externaldrive" }
        let enabled = config.enabledShares.count
        if enabled > 0 && connectedCount == enabled { return "externaldrive.connected.to.line.below.fill" }
        if connectedCount > 0 || isConnecting { return "externaldrive.connected.to.line.below" }
        return "externaldrive"
    }

    var statusText: String {
        switch server {
        case .notConfigured: return "Not set up yet"
        case .unknown: return connectedCount > 0 ? "Connected" : "Not connected"
        case .checking: return "Looking for \(config.host)…"
        case .waking: return "Waking up \(config.host)…"
        case .online(let address): return "Online · \(address)"
        case .offline: return "\(config.host) is offline"
        }
    }

    /// Reads the list of mounted volumes (never touches the network) and updates states.
    func refreshMounts() {
        let ids = HostNames.identifiers(host: config.host, lastKnownIPv4: config.lastKnownIPv4)
        let mounted = Mounter.mountedSMBVolumes().filter { ids.contains(HostNames.normalize($0.host)) }
        var newStates: [String: ShareState] = [:]
        for share in config.shares {
            if let volume = mounted.first(where: { $0.share.caseInsensitiveCompare(share.name) == .orderedSame }) {
                newStates[share.name] = .connected(path: volume.path)
            } else {
                switch shares[share.name] {
                case .connecting?: newStates[share.name] = .connecting
                case .failed(let why)?: newStates[share.name] = .failed(why)
                default: newStates[share.name] = .disconnected
                }
            }
        }
        if newStates != shares { shares = newStates }
        syncLinkFolder()
    }

    private func syncLinkFolder() {
        guard config.isConfigured, config.linkFolderEnabled else { return }
        let entries = config.enabledShares.map { (name: $0.name, mountPath: mountPath(of: $0.name)) }
        let links = LinkFolder.links(folderName: config.linkFolderName, shares: entries, downloadsShare: config.downloadsShare)
        let managed = LinkFolder.sync(folderName: config.linkFolderName, links: links, managed: config.managedLinks)
        if managed != config.managedLinks { mutateConfig { $0.managedLinks = managed } }
    }

    func refreshCapacities() async {
        for share in config.shares {
            guard let path = mountPath(of: share.name) else {
                capacities[share.name] = nil
                staleCounts[share.name] = 0
                continue
            }
            if let value = await Mounter.capacity(path: path) {
                capacities[share.name] = Capacity(free: value.free, total: value.total)
                staleCounts[share.name] = 0
            } else {
                // The mount is not answering. After ~90 s, drop it so Finder does not
                // hang on it; the reconnect logic mounts it again when the PC is back.
                let count = (staleCounts[share.name] ?? 0) + 1
                staleCounts[share.name] = count
                if count >= 3 && config.autoReconnect {
                    staleCounts[share.name] = 0
                    try? await Mounter.unmount(path: path, force: true)
                    refreshMounts()
                }
            }
        }
    }

    // MARK: - Connecting

    func connectAll(reason: ConnectReason) async {
        guard config.isConfigured, !isConnecting else { return }
        if reason == .user {
            manuallyDisconnected.removeAll()
            message = nil
        }
        refreshMounts()
        let pending = config.enabledShares.filter {
            mountPath(of: $0.name) == nil && (reason == .user || !manuallyDisconnected.contains($0.name))
        }
        guard !pending.isEmpty else { return }

        isConnecting = true
        defer { isConnecting = false }

        let allowWake = config.wakeOnConnect && [.launch, .macWoke, .user].contains(reason)
        guard let host = await reachHost(allowWake: allowWake) else {
            server = .offline
            if reason == .user {
                message = "Can't reach \(config.host). Make sure the PC is on and on the same network."
                if MACAddress(config.macAddress) == nil {
                    message! += " (Add its wake address in Settings so the Mac can wake it.)"
                }
            }
            failedAutomaticAttempts += 1
            let delay = min(300.0, 30.0 * pow(2.0, Double(failedAutomaticAttempts - 1)))
            nextAutomaticAttempt = Date().addingTimeInterval(delay)
            return
        }
        failedAutomaticAttempts = 0

        guard let password = Keychain.password(host: config.host, user: config.username) else {
            message = "The password is not saved yet. Open Settings and enter it."
            return
        }
        for share in pending {
            await mount(share.name, host: host, password: password)
        }
        refreshMounts()
        await refreshCapacities()
    }

    func connect(_ share: String) async {
        manuallyDisconnected.remove(share)
        guard mountPath(of: share) == nil else { return }
        guard let host = await reachHost(allowWake: config.wakeOnConnect) else {
            server = .offline
            message = "Can't reach \(config.host)."
            return
        }
        guard let password = Keychain.password(host: config.host, user: config.username) else {
            message = "The password is not saved yet. Open Settings and enter it."
            return
        }
        await mount(share, host: host, password: password)
        refreshMounts()
        await refreshCapacities()
    }

    func disconnect(_ share: String) async {
        guard let path = mountPath(of: share) else { return }
        manuallyDisconnected.insert(share)
        do {
            try await Mounter.unmount(path: path, force: false)
        } catch {
            message = "\"\(share)\" is in use. Close files on it and try again. (\(error.localizedDescription))"
        }
        refreshMounts()
    }

    func disconnectAll() async {
        for share in config.shares where mountPath(of: share.name) != nil {
            await disconnect(share.name)
        }
    }

    /// Sends Wake-on-LAN now and waits for the PC to answer.
    func wakePC() async {
        guard let mac = MACAddress(config.macAddress) else {
            message = "Add the PC's wake address (MAC) in Settings first. \"Find Drives\" fills it in automatically."
            return
        }
        server = .waking
        if !WakeOnLAN.send(mac: mac, lastKnownIPv4: config.lastKnownIPv4) {
            message = "macOS blocked the wake signal. Allow PC Storage in System Settings › Privacy & Security › Local Network."
        }
        if await waitForPC(mac: mac, seconds: 120) != nil {
            message = nil
            if config.autoMount { await connectAll(reason: .user) }
        } else {
            server = .offline
            message = "The PC did not wake up. Check Wake-on-LAN in its BIOS/UEFI and that it uses Ethernet."
        }
    }

    private func reachHost(allowWake: Bool) async -> String? {
        server = .checking
        if let host = await probeCandidates() { return host }
        guard allowWake, let mac = MACAddress(config.macAddress) else { return nil }
        server = .waking
        WakeOnLAN.send(mac: mac, lastKnownIPv4: config.lastKnownIPv4)
        return await waitForPC(mac: mac, seconds: 120)
    }

    private func waitForPC(mac: MACAddress, seconds: TimeInterval) async -> String? {
        let deadline = Date().addingTimeInterval(seconds)
        var resendAt = Date().addingTimeInterval(20)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if let host = await probeCandidates() { return host }
            if Date() >= resendAt {
                WakeOnLAN.send(mac: mac, lastKnownIPv4: config.lastKnownIPv4)
                resendAt = Date().addingTimeInterval(20)
            }
        }
        return nil
    }

    /// Tries each way of reaching the PC; returns the host string to mount with.
    private func probeCandidates() async -> String? {
        for candidate in HostNames.candidates(host: config.host, lastKnownIPv4: config.lastKnownIPv4) {
            guard let result = await Reachability.probe(host: candidate) else { continue }
            if let ip = result.ipv4, ip != config.lastKnownIPv4 {
                mutateConfig { $0.lastKnownIPv4 = ip }
            }
            server = .online(result.ipv4 ?? candidate)
            // NetFS needs a resolvable host; for a Bonjour service name use the IP we reached.
            if HostNames.isBonjourServiceName(candidate) { return result.ipv4 ?? candidate }
            return candidate
        }
        return nil
    }

    private func mount(_ share: String, host: String, password: String) async {
        shares[share] = .connecting
        do {
            let path = try await Mounter.mount(host: host, share: share, user: config.username, password: password)
            shares[share] = .connected(path: path)
        } catch let error as MountError where error.isAlreadyMounted {
            shares[share] = .disconnected
            refreshMounts()
        } catch {
            shares[share] = .failed(error.localizedDescription)
            message = error.localizedDescription
        }
    }

    // MARK: - Finder

    func openLinkFolder() {
        let url = LinkFolder.url(name: config.linkFolderName)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else if let first = config.enabledShares.compactMap({ mountPath(of: $0.name) }).first {
            NSWorkspace.shared.open(URL(fileURLWithPath: first))
        }
    }

    func reveal(_ share: String) {
        guard let path = mountPath(of: share) else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    // MARK: - Downloads

    /// Creates the "Downloads" folder on the chosen PC drive (if the drive is connected).
    /// Runs off the main thread with a timeout, so a vanished PC can't freeze the app.
    @discardableResult
    func prepareDownloadsFolder() async -> URL? {
        guard !config.downloadsShare.isEmpty, let mount = mountPath(of: config.downloadsShare) else { return nil }
        let url = URL(fileURLWithPath: mount).appendingPathComponent("Downloads", isDirectory: true)
        let error = await withTimeout(seconds: 10) { () -> String? in
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                return ""
            } catch {
                return error.localizedDescription
            }
        }
        if error == "" { return url }
        message = "Could not open the Downloads folder on \(config.downloadsShare): \(error ?? "the PC did not answer")"
        return nil
    }

    /// Moves finished files from ~/Downloads to the PC (when enabled and connected).
    func moveFinishedDownloads() async {
        guard config.autoMoveDownloads, !isMovingDownloads, let destination = await prepareDownloadsFolder() else { return }
        isMovingDownloads = true
        defer { isMovingDownloads = false }

        let source = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        let snapshot = await withTimeout(seconds: 20) { () -> [String: DownloadMover.Snapshot]? in
            Self.snapshot(of: source)
        } ?? [:]
        downloadMover.minimumBytes = Int64(max(0, config.autoMoveMinimumMB)) * 1_048_576
        let ready = downloadMover.ready(current: snapshot)

        for name in ready {
            let from = source.appendingPathComponent(name)
            let result = await Task.detached(priority: .utility) { () -> Result<String, Error> in
                do { return .success(try Self.moveFile(from, toFolder: destination)) } catch { return .failure(error) }
            }.value
            switch result {
            case .success(let finalName):
                downloadLog.insert("Moved \(finalName) to \(config.downloadsShare)", at: 0)
            case .failure(let error):
                downloadLog.insert("Could not move \(name): \(error.localizedDescription)", at: 0)
            }
            if downloadLog.count > 20 { downloadLog.removeLast(downloadLog.count - 20) }
        }
    }

    nonisolated private static func snapshot(of folder: URL) -> [String: DownloadMover.Snapshot] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return [:] }
        var result: [String: DownloadMover.Snapshot] = [:]
        for name in names {
            guard let attrs = try? fm.attributesOfItem(atPath: folder.appendingPathComponent(name).path),
                  attrs[.type] as? FileAttributeType == .typeRegular else { continue }   // files only
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let modified = attrs[.modificationDate] as? Date ?? Date()
            result[name] = DownloadMover.Snapshot(size: size, modified: modified)
        }
        return result
    }

    /// Copies, checks the size of the copy, then deletes the original.
    nonisolated private static func moveFile(_ source: URL, toFolder folder: URL) throws -> String {
        let fm = FileManager.default
        let name = DownloadMover.uniqueName(source.lastPathComponent) {
            fm.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
        let destination = folder.appendingPathComponent(name)
        try fm.copyItem(at: source, to: destination)
        let originalSize = (try fm.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.int64Value
        let copySize = (try fm.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value
        guard originalSize != nil, originalSize == copySize else {
            try? fm.removeItem(at: destination)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "the copy on the PC has the wrong size"])
        }
        try fm.removeItem(at: source)
        return name
    }

    // MARK: - Finder display

    static var showsServersOnDesktop: Bool {
        UserDefaults(suiteName: "com.apple.finder")?.bool(forKey: "ShowMountedServersOnDesktop") ?? false
    }

    /// Shows connected PC drives as icons on the Desktop (like an external disk).
    /// Finder is relaunched so the change takes effect.
    func setShowServersOnDesktop(_ show: Bool) async {
        _ = await ProcessRunner.run("/usr/bin/defaults", ["write", "com.apple.finder", "ShowMountedServersOnDesktop", "-bool", show ? "true" : "false"])
        _ = await ProcessRunner.run("/usr/bin/killall", ["Finder"])
    }
}
