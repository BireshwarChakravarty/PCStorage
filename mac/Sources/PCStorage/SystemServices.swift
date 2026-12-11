import Foundation
import Network
import NetFS
import Security
import PCStorageCore

// MARK: - Small concurrency helpers

/// Runs `body` exactly once even if several callers race to finish.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// Thread-safe cancel flag for long file operations.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}

/// Lets a frequently called callback through at most every `interval` seconds.
final class Throttle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast
    private let interval: TimeInterval
    init(interval: TimeInterval) { self.interval = interval }
    func shouldFire() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        guard now.timeIntervalSince(last) >= interval else { return false }
        last = now
        return true
    }
}

/// Runs a blocking call on a background queue and gives up after `seconds`
/// (the call keeps running, but the caller is never stuck behind a dead network mount).
func withTimeout<T>(seconds: TimeInterval, _ work: @escaping () -> T?) async -> T? {
    await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
        let once = OnceFlag()
        DispatchQueue.global(qos: .utility).async {
            let value = work()
            if once.claim() { continuation.resume(returning: value) }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) {
            if once.claim() { continuation.resume(returning: nil) }
        }
    }
}

// MARK: - Running command-line tools

struct ProcessResult {
    let status: Int32
    let stdout: String
    let stderr: String
    let timedOut: Bool
}

enum ProcessRunner {
    static func run(_ executable: String, _ arguments: [String], stdin: String? = nil,
                    timeout: TimeInterval = 30) async -> ProcessResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runSync(executable, arguments, stdin: stdin, timeout: timeout))
            }
        }
    }

    static func runSync(_ executable: String, _ arguments: [String], stdin: String?, timeout: TimeInterval) -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = inPipe

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            return ProcessResult(status: -1, stdout: "", stderr: error.localizedDescription, timedOut: false)
        }

        var outData = Data(), errData = Data()
        let readers = DispatchGroup()
        readers.enter()
        DispatchQueue.global().async { outData = outPipe.fileHandleForReading.readDataToEndOfFile(); readers.leave() }
        readers.enter()
        DispatchQueue.global().async { errData = errPipe.fileHandleForReading.readDataToEndOfFile(); readers.leave() }

        if let stdin, let data = stdin.data(using: .utf8) {
            try? inPipe.fileHandleForWriting.write(contentsOf: data)   // SIGPIPE is ignored app-wide
        }
        try? inPipe.fileHandleForWriting.close()

        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            _ = exited.wait(timeout: .now() + 2)
        }
        _ = readers.wait(timeout: .now() + 2)
        return ProcessResult(status: timedOut ? -2 : process.terminationStatus,
                             stdout: String(decoding: outData, as: UTF8.self),
                             stderr: String(decoding: errData, as: UTF8.self),
                             timedOut: timedOut)
    }
}

// MARK: - Reaching the PC

enum Reachability {
    struct Result {
        let host: String
        let ipv4: String?
    }

    /// Opens (and immediately closes) a TCP connection to the PC's SMB port.
    /// Works for IP addresses, DNS/mDNS names and `Name._smb._tcp.local` Bonjour services.
    static func probe(host: String, port: UInt16 = 445, timeout: TimeInterval = 3) async -> Result? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Result?, Never>) in
            let endpoint: NWEndpoint
            if HostNames.isBonjourServiceName(host) {
                endpoint = .service(name: HostNames.bonjourInstance(host), type: "_smb._tcp", domain: "local", interface: nil)
            } else {
                endpoint = .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 445)
            }
            let connection = NWConnection(to: endpoint, using: .tcp)
            let once = OnceFlag()
            @Sendable func finish(_ result: Result?) {
                guard once.claim() else { return }
                connection.cancel()
                continuation.resume(returning: result)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    var ip: String?
                    if case .hostPort(let remoteHost, _)? = connection.currentPath?.remoteEndpoint,
                       case .ipv4(let address) = remoteHost {
                        ip = address.rawValue.map { String($0) }.joined(separator: ".")
                    }
                    finish(Result(host: host, ipv4: ip))
                case .failed, .cancelled, .waiting:
                    finish(nil)
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }
}

// MARK: - Mounting

struct MountError: LocalizedError {
    let code: Int32
    let share: String

    var isAlreadyMounted: Bool { code == EEXIST }

    var errorDescription: String? {
        switch code {
        case ENOENT: return "\"\(share)\" was not found on the PC. Was it renamed or un-shared?"
        case EAUTH, EACCES, EPERM: return "The PC refused the account name or password for \"\(share)\"."
        case ETIMEDOUT, EHOSTDOWN, EHOSTUNREACH, ECONNREFUSED, ENETUNREACH:
            return "The PC did not answer. Is it on and on the same network?"
        case EBUSY: return "\"\(share)\" is busy."
        default: return "Could not connect \"\(share)\" (error \(code))."
        }
    }
}

struct MountedVolume {
    let path: String
    let host: String
    let share: String
}

enum Mounter {
    /// Mounts `smb://host/share` under /Volumes using the NetFS framework (the same
    /// machinery Finder's "Connect to Server" uses), without any dialogs.
    static func mount(host: String, share: String, user: String, password: String) async throws -> String {
        guard let url = HostNames.smbURL(host: host, share: share) else {
            throw MountError(code: EINVAL, share: share)
        }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                // Keys spelled out: kNAUIOptionKey = "UIOption", kNAUIOptionNoUI = "NoUI",
                // kNetFSSoftMountKey = "SoftMount".
                let openOptions = NSMutableDictionary()
                openOptions["UIOption"] = "NoUI"
                let mountOptions = NSMutableDictionary()
                // Soft mount: if the PC disappears, file operations fail after a timeout
                // instead of hanging Finder and apps forever.
                mountOptions["SoftMount"] = true

                var mountPoints: Unmanaged<CFArray>?
                let status = NetFSMountURLSync(url as CFURL, nil, user as CFString, password as CFString,
                                               openOptions as CFMutableDictionary,
                                               mountOptions as CFMutableDictionary,
                                               &mountPoints)
                let points = (mountPoints?.takeRetainedValue() as? [String]) ?? []
                if status == 0 {
                    continuation.resume(returning: points.first ?? "/Volumes/\(share)")
                } else {
                    continuation.resume(throwing: MountError(code: status, share: share))
                }
            }
        }
    }

    static func unmount(path: String, force: Bool) async throws {
        if force {
            let result = await ProcessRunner.run("/usr/sbin/diskutil", ["unmount", "force", path], timeout: 30)
            if result.status != 0 {
                throw NSError(domain: "PCStorage", code: Int(result.status),
                              userInfo: [NSLocalizedDescriptionKey: result.stderr.isEmpty ? "Could not disconnect." : result.stderr])
            }
            return
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            FileManager.default.unmountVolume(at: URL(fileURLWithPath: path), options: [.withoutUI]) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    /// Currently mounted SMB volumes. Uses `getmntinfo(MNT_NOWAIT)`, which never
    /// touches the network, so it cannot hang on a dead mount. Call on the main thread.
    static func mountedSMBVolumes() -> [MountedVolume] {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&buffer, MNT_NOWAIT)
        guard count > 0, let buffer else { return [] }
        var result: [MountedVolume] = []
        for index in 0..<Int(count) {
            var fs = buffer[index]
            guard cString(&fs.f_fstypename) == "smbfs" else { continue }
            let from = cString(&fs.f_mntfromname)
            let on = cString(&fs.f_mntonname)
            if let parsed = Parsers.smbMountSource(from) {
                result.append(MountedVolume(path: on, host: parsed.host, share: parsed.share))
            }
        }
        return result
    }

    private static func cString<T>(_ tuple: inout T) -> String {
        withUnsafePointer(to: &tuple) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { String(cString: $0) }
        }
    }

    /// Free/total bytes of a mounted volume, or nil if it does not answer in time.
    static func capacity(path: String, timeout: TimeInterval = 5) async -> (free: Int64, total: Int64)? {
        await withTimeout(seconds: timeout) { () -> (free: Int64, total: Int64)? in
            var info = statfs()
            guard statfs(path, &info) == 0 else { return nil }
            let blockSize = Int64(info.f_bsize)
            return (Int64(info.f_bavail) * blockSize, Int64(info.f_blocks) * blockSize)
        }
    }
}

// MARK: - Listing the PC's shared drives

enum ShareLister {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    static func list(host: String, user: String, password: String) async throws -> [String] {
        let encodedUser = HostNames.encodeUserInfo(user)
        // First try handing the password over on standard input, so it never appears
        // in the process list. Older/newer smbutil builds may insist on a terminal; then
        // fall back to putting it in the URL (visible only briefly, only on this Mac).
        let viaStdin = await ProcessRunner.run("/usr/bin/smbutil", ["view", "//\(encodedUser)@\(host)"],
                                               stdin: password + "\n", timeout: 20)
        if viaStdin.status == 0 {
            return Parsers.diskShares(fromSmbutilView: viaStdin.stdout)
        }
        let viaURL = await ProcessRunner.run(
            "/usr/bin/smbutil",
            ["view", "//\(encodedUser):\(HostNames.encodeUserInfo(password))@\(host)"],
            timeout: 20)
        if viaURL.status == 0 {
            return Parsers.diskShares(fromSmbutilView: viaURL.stdout)
        }
        throw Failure(errorDescription: friendly(viaURL.stderr.isEmpty ? viaStdin.stderr : viaURL.stderr))
    }

    private static func friendly(_ stderr: String) -> String {
        let text = stderr.lowercased()
        if text.contains("authentication") || text.contains("password") || text.contains("logon failure") {
            return "The PC refused the account name or password. Use the local account created by the Windows setup (not a Microsoft account or PIN)."
        }
        if text.contains("timed out") || text.contains("no route") || text.contains("unreachable") || text.contains("refused") {
            return "The PC did not answer on the file-sharing port. Check that the Windows setup finished and the PC's network is set to Private."
        }
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Could not list the PC's drives." : trimmed
    }
}

enum ARPLookup {
    /// The PC's hardware (MAC) address for Wake-on-LAN, read from the Mac's ARP cache
    /// right after talking to the PC.
    static func macAddress(for ip: String) async -> MACAddress? {
        let result = await ProcessRunner.run("/usr/sbin/arp", ["-n", ip], timeout: 5)
        return Parsers.macAddress(fromArp: result.stdout, ip: ip)
    }
}

// MARK: - Wake-on-LAN

enum WakeOnLAN {
    /// Sends the magic packet to the global broadcast address, every active
    /// interface's broadcast address, the PC's /24 broadcast and its last IP,
    /// on UDP ports 9 and 7. Returns false if nothing could be sent (for example
    /// when macOS Local Network access has not been allowed yet).
    @discardableResult
    static func send(mac: MACAddress, lastKnownIPv4: String?) -> Bool {
        var targets: [String] = ["255.255.255.255"]
        targets.append(contentsOf: interfaceBroadcastAddresses())
        if let ip = lastKnownIPv4, HostNames.isIPv4(ip) {
            let parts = ip.split(separator: ".")
            targets.append("\(parts[0]).\(parts[1]).\(parts[2]).255")
            targets.append(ip)
        }

        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var enable: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &enable, socklen_t(MemoryLayout<Int32>.size))

        let packet = mac.magicPacket
        var sentAny = false
        var seen = Set<String>()
        for target in targets where seen.insert(target).inserted {
            for port: UInt16 in [9, 7] {
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = port.bigEndian
                guard inet_pton(AF_INET, target, &address.sin_addr) == 1 else { continue }
                let sent = packet.withUnsafeBytes { bytes -> Int in
                    withUnsafePointer(to: &address) { pointer in
                        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                if sent == packet.count { sentAny = true }
            }
        }
        return sentAny
    }

    private static func interfaceBroadcastAddresses() -> [String] {
        var result: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            let flags = Int32(bitPattern: entry.pointee.ifa_flags)
            if let address = entry.pointee.ifa_addr,
               address.pointee.sa_family == sa_family_t(AF_INET),
               flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, flags & IFF_BROADCAST != 0,
               let broadcast = entry.pointee.ifa_dstaddr {   // ifa_broadaddr on BSD
                var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                broadcast.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    var raw = sin.pointee.sin_addr
                    _ = inet_ntop(AF_INET, &raw, &text, socklen_t(INET_ADDRSTRLEN))
                }
                let value = String(cString: text)
                if HostNames.isIPv4(value) && value != "0.0.0.0" { result.append(value) }
            }
            cursor = entry.pointee.ifa_next
        }
        return result
    }
}

// MARK: - Keychain

enum Keychain {
    private static let service = "PC Storage for Mac"

    private static func baseQuery(host: String, user: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "\(user)@\(HostNames.normalize(host))",
        ]
    }

    static func save(password: String, host: String, user: String) throws {
        let query = baseQuery(host: host, user: user)
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = Data(password.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        item[kSecAttrLabel as String] = "PC Storage: \(user) on \(host)"
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            let message = (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "Could not save the password in the Keychain: \(message)"])
        }
    }

    static func password(host: String, user: String) -> String? {
        var query = baseQuery(host: host, user: user)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(host: String, user: String) {
        SecItemDelete(baseQuery(host: host, user: user) as CFDictionary)
    }
}

// MARK: - Finding PCs on the network

@MainActor
final class ServerBrowser: ObservableObject {
    @Published private(set) var names: [String] = []
    private var browser: NWBrowser?

    func start() {
        stop()
        let browser = NWBrowser(for: .bonjour(type: "_smb._tcp", domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            var found = Set<String>()
            for result in results {
                if case .service(let name, _, _, _) = result.endpoint { found.insert(name) }
            }
            let sorted = found.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            Task { @MainActor in self?.names = sorted }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }
}
