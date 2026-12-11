import XCTest
@testable import PCStorageCore

final class MACAddressTests: XCTestCase {
    func testParsesCommonFormats() {
        let expected: [UInt8] = [0xA4, 0xBB, 0x6D, 0x01, 0x02, 0x0F]
        for text in ["A4-BB-6D-01-02-0F", "a4:bb:6d:01:02:0f", "a4bb6d01020f", "a4bb.6d01.020f", "a4:bb:6d:1:2:f", "  A4:BB:6D:01:02:0F\n"] {
            XCTAssertEqual(MACAddress(text)?.bytes, expected, text)
        }
    }

    func testRejectsInvalid() {
        for text in ["", "a4:bb:6d:01:02", "zz:bb:6d:01:02:0f", "a4:bb:6d:01:02:0f:11", "00:00:00:00:00:00", "ff:ff:ff:ff:ff:ff", "a4bb6d01020", "a4:bb:6d:01:002:0f"] {
            XCTAssertNil(MACAddress(text), text)
        }
    }

    func testMagicPacket() {
        let mac = MACAddress("01:02:03:04:05:06")!
        let packet = mac.magicPacket
        XCTAssertEqual(packet.count, 102)
        XCTAssertEqual(Array(packet[0..<6]), [UInt8](repeating: 0xFF, count: 6))
        for i in 0..<16 {
            XCTAssertEqual(Array(packet[(6 + i * 6)..<(12 + i * 6)]), [1, 2, 3, 4, 5, 6])
        }
        XCTAssertEqual(mac.description, "01:02:03:04:05:06")
    }
}

final class ParserTests: XCTestCase {
    func testSmbutilView() {
        let output = """
        Share                                           Type    Comments
        -------------------------------
        IPC$                                            Pipe    Remote IPC
        ADMIN$                                          Disk    Remote Admin
        C$                                              Disk    Default share
        Media                                           Disk    PC Storage for Mac
        My Games                                        Disk
        DESKTOP-1 Storage                               Disk    PC Storage for Mac
        Printer1                                        Printer

        6 shares listed
        """
        XCTAssertEqual(Parsers.diskShares(fromSmbutilView: output), ["Media", "My Games", "DESKTOP-1 Storage"])
    }

    func testSmbutilViewIgnoresHeaderAndGarbage() {
        XCTAssertEqual(Parsers.diskShares(fromSmbutilView: "smbutil: server rejected the connection: Authentication error\n"), [])
        XCTAssertEqual(Parsers.diskShares(fromSmbutilView: ""), [])
    }

    func testArp() {
        let output = "? (192.168.1.20) at a4:bb:6d:1:2:3 on en0 ifscope [ethernet]\n"
        XCTAssertEqual(Parsers.macAddress(fromArp: output, ip: "192.168.1.20")?.description, "A4:BB:6D:01:02:03")
        XCTAssertNil(Parsers.macAddress(fromArp: "? (192.168.1.21) at (incomplete) on en0 ifscope [ethernet]", ip: "192.168.1.21"))
        XCTAssertNil(Parsers.macAddress(fromArp: output, ip: "192.168.1.2"))
    }

    func testMountSource() {
        var r = Parsers.smbMountSource("//macstorage@DESKTOP-1._smb._tcp.local/My%20Media")
        XCTAssertEqual(r?.user, "macstorage")
        XCTAssertEqual(r?.host, "DESKTOP-1._smb._tcp.local")
        XCTAssertEqual(r?.share, "My Media")

        r = Parsers.smbMountSource("//WORKGROUP;bob@192.168.1.20/Games")
        XCTAssertEqual(r?.user, "bob")
        XCTAssertEqual(r?.host, "192.168.1.20")
        XCTAssertEqual(r?.share, "Games")

        r = Parsers.smbMountSource("//nas.local/Share/sub")
        XCTAssertNil(r?.user)
        XCTAssertEqual(r?.share, "Share")

        XCTAssertNil(Parsers.smbMountSource("/dev/disk1s1"))
        XCTAssertNil(Parsers.smbMountSource("//host"))
    }
}

final class HostNameTests: XCTestCase {
    func testIPv4() {
        XCTAssertTrue(HostNames.isIPv4("192.168.1.20"))
        XCTAssertFalse(HostNames.isIPv4("192.168.1"))
        XCTAssertFalse(HostNames.isIPv4("192.168.1.256"))
        XCTAssertFalse(HostNames.isIPv4("desktop.local"))
    }

    func testNormalize() {
        XCTAssertEqual(HostNames.normalize("DESKTOP-1"), "desktop-1")
        XCTAssertEqual(HostNames.normalize("desktop-1.local."), "desktop-1")
        XCTAssertEqual(HostNames.normalize("DESKTOP-1._smb._tcp.local"), "desktop-1")
    }

    func testCandidates() {
        XCTAssertEqual(HostNames.candidates(host: "DESKTOP-1", lastKnownIPv4: "192.168.1.20"),
                       ["DESKTOP-1.local", "DESKTOP-1", "DESKTOP-1._smb._tcp.local", "192.168.1.20"])
        XCTAssertTrue(HostNames.isBonjourServiceName("Gaming PC._smb._tcp.local"))
        XCTAssertEqual(HostNames.bonjourInstance("Gaming PC._smb._tcp.local"), "Gaming PC")
        XCTAssertEqual(HostNames.bonjourInstance("pc.local"), "pc.local")
        XCTAssertEqual(HostNames.candidates(host: "192.168.1.20", lastKnownIPv4: "192.168.1.20"), ["192.168.1.20"])
        XCTAssertEqual(HostNames.candidates(host: "pc.lan", lastKnownIPv4: nil), ["pc.lan"])
        XCTAssertEqual(HostNames.candidates(host: "Gaming PC", lastKnownIPv4: ""), ["Gaming PC._smb._tcp.local"])
    }

    func testIdentifiers() {
        XCTAssertEqual(HostNames.identifiers(host: "DESKTOP-1.local", lastKnownIPv4: "10.0.0.5"), ["desktop-1", "10.0.0.5"])
    }

    func testSmbURL() {
        XCTAssertEqual(HostNames.smbURL(host: "desktop-1.local", share: "My Media")?.absoluteString, "smb://desktop-1.local/My%20Media")
        XCTAssertEqual(HostNames.encodeUserInfo("p@ss:w/rd"), "p%40ss%3Aw%2Frd")
    }
}

final class ConfigTests: XCTestCase {
    func testRoundTripAndDefaults() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ConfigStore(url: dir.appendingPathComponent("config.json"))
        XCTAssertEqual(store.load(), AppConfig())

        var config = AppConfig()
        config.host = "DESKTOP-1"
        config.username = "macstorage"
        config.shares = [ShareConfig(name: "Media"), ShareConfig(name: "Games", enabled: false)]
        config.offloads = [OffloadRecord(originalPath: "/Users/me/Movies/Old", share: "Media", pathInShare: "Offloaded from Mac/Movies/Old", bytes: 42, date: Date(timeIntervalSince1970: 1_700_000_000))]
        try store.save(config)
        XCTAssertEqual(store.load(), config)
        XCTAssertTrue(config.isConfigured)
        XCTAssertEqual(config.enabledShares.map(\.name), ["Media"])
    }

    func testOldConfigMissingKeys() throws {
        let json = #"{"host":"pc","username":"u"}"#.data(using: .utf8)!
        let config = try JSONDecoder().decode(AppConfig.self, from: json)
        XCTAssertEqual(config.host, "pc")
        XCTAssertTrue(config.autoMount)
        XCTAssertEqual(config.linkFolderName, "PC Storage")
    }
}

final class OffloadTests: XCTestCase {
    var root: URL!
    var home: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pcs-" + UUID().uuidString)
        home = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        // Resolve /tmp symlinks (e.g. /private/var on macOS) so path checks are stable.
        home = home.resolvingSymlinksInPath()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeTree(at base: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: base.appendingPathComponent("sub/deeper"), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 1000).write(to: base.appendingPathComponent("a.bin"))
        try Data(repeating: 1, count: 12345).write(to: base.appendingPathComponent("sub/b.bin"))
        try Data().write(to: base.appendingPathComponent("sub/deeper/empty.txt"))
        try Data([1]).write(to: base.appendingPathComponent(".DS_Store"))
        try fm.createSymbolicLink(atPath: base.appendingPathComponent("link").path, withDestinationPath: "sub/b.bin")
    }

    func testValidate() throws {
        let fm = FileManager.default
        let movies = home.appendingPathComponent("Movies")
        let project = movies.appendingPathComponent("Old Project")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        let link = home.appendingPathComponent("PC Storage")
        try fm.createDirectory(at: link, withIntermediateDirectories: true)

        XCTAssertNil(Offload.validate(source: project, home: home, linkFolder: link))
        XCTAssertNotNil(Offload.validate(source: movies, home: home, linkFolder: link), "protected top-level folder")
        XCTAssertNotNil(Offload.validate(source: home, home: home, linkFolder: link), "home itself")
        XCTAssertNotNil(Offload.validate(source: link, home: home, linkFolder: link), "link folder")
        XCTAssertNotNil(Offload.validate(source: root, home: home, linkFolder: link), "outside home")

        let lib = home.appendingPathComponent("Library/Caches")
        try fm.createDirectory(at: lib, withIntermediateDirectories: true)
        XCTAssertNotNil(Offload.validate(source: lib, home: home, linkFolder: link))

        let photos = home.appendingPathComponent("Pictures/Photos Library.photoslibrary")
        try fm.createDirectory(at: photos, withIntermediateDirectories: true)
        XCTAssertNotNil(Offload.validate(source: photos, home: home, linkFolder: link))
        XCTAssertNotNil(Offload.validate(source: home.appendingPathComponent("Pictures"), home: home, linkFolder: link))

        let withLibrary = home.appendingPathComponent("Archive")
        try fm.createDirectory(at: withLibrary.appendingPathComponent("Old.photoslibrary"), withIntermediateDirectories: true)
        XCTAssertNotNil(Offload.validate(source: withLibrary, home: home, linkFolder: link))

        let symlink = home.appendingPathComponent("Linked")
        try fm.createSymbolicLink(at: symlink, withDestinationURL: project)
        XCTAssertNotNil(Offload.validate(source: symlink, home: home, linkFolder: link))

        XCTAssertNotNil(Offload.validate(source: home.appendingPathComponent("missing"), home: home, linkFolder: link))
    }

    func testCopyAndVerify() throws {
        let src = home.appendingPathComponent("Projects/Old")
        try makeTree(at: src)
        let dst = root.appendingPathComponent("share/Offloaded from Mac/Projects/Old")

        var lastProgress: Offload.Progress?
        let total = try Offload.copyTree(from: src.path, to: dst.path) { p in lastProgress = p; return true }
        XCTAssertEqual(total, 1000 + 12345)
        XCTAssertEqual(lastProgress?.copiedBytes, total)
        XCTAssertEqual(lastProgress?.copiedFiles, 3)
        XCTAssertEqual(lastProgress?.fraction, 1)
        XCTAssertEqual(try Offload.verify(source: src.path, copy: dst.path), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.appendingPathComponent(".DS_Store").path))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: dst.appendingPathComponent("link").path), "sub/b.bin")

        // Tamper with the copy: verification must notice.
        try Data(repeating: 1, count: 10).write(to: dst.appendingPathComponent("sub/b.bin"))
        try FileManager.default.removeItem(at: dst.appendingPathComponent("a.bin"))
        let problems = try Offload.verify(source: src.path, copy: dst.path)
        XCTAssertEqual(problems.count, 2)

        // Destination must not already exist.
        XCTAssertThrowsError(try Offload.copyTree(from: src.path, to: dst.path) { _ in true })
    }

    func testCancelRemovesPartialCopy() throws {
        let src = home.appendingPathComponent("Projects/Old")
        try makeTree(at: src)
        let dst = root.appendingPathComponent("share/copy")
        var calls = 0
        XCTAssertThrowsError(try Offload.copyTree(from: src.path, to: dst.path) { _ in calls += 1; return calls < 2 }) { error in
            XCTAssertEqual(error as? Offload.Failure, .cancelled)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.path))
    }

    func testPathInShare() {
        let src = home.appendingPathComponent("Movies/Old Project")
        XCTAssertEqual(Offload.pathInShare(for: src, home: home, macName: "Mac mini"), "Offloaded from Mac mini/Movies/Old Project")
    }
}

final class DownloadMoverTests: XCTestCase {
    func testInProgressNames() {
        for name in ["movie.mkv.crdownload", "big.iso.part", "file.zip.download", ".hidden", "~$report.docx", "x.opdownload"] {
            XCTAssertTrue(DownloadMover.looksInProgress(name), name)
        }
        for name in ["movie.mkv", "Installer.dmg", "archive.tar.gz", "README"] {
            XCTAssertFalse(DownloadMover.looksInProgress(name), name)
        }
    }

    func testReadyNeedsTwoStableChecks() {
        var mover = DownloadMover(settleSeconds: 20, minimumBytes: 100)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let growing1 = DownloadMover.Snapshot(size: 500, modified: t0)
        let small = DownloadMover.Snapshot(size: 10, modified: t0)
        let done = DownloadMover.Snapshot(size: 9000, modified: t0)

        // First sight: nothing is ready yet.
        XCTAssertEqual(mover.ready(current: ["a.iso": growing1, "s.txt": small, "d.mkv": done, "p.part": done], now: t0.addingTimeInterval(30)), [])
        // a.iso grew, s.txt too small, p.part in progress, d.mkv stable and old enough.
        let growing2 = DownloadMover.Snapshot(size: 800, modified: t0.addingTimeInterval(25))
        XCTAssertEqual(mover.ready(current: ["a.iso": growing2, "s.txt": small, "d.mkv": done, "p.part": done], now: t0.addingTimeInterval(60)), ["d.mkv"])
        // a.iso stable now but modified too recently.
        XCTAssertEqual(mover.ready(current: ["a.iso": growing2], now: t0.addingTimeInterval(40)), [])
        XCTAssertEqual(mover.ready(current: ["a.iso": growing2], now: t0.addingTimeInterval(90)), ["a.iso"])
    }

    func testUniqueName() {
        let taken: Set<String> = ["movie.mkv", "movie 2.mkv", "notes"]
        XCTAssertEqual(DownloadMover.uniqueName("movie.mkv", exists: taken.contains), "movie 3.mkv")
        XCTAssertEqual(DownloadMover.uniqueName("notes", exists: taken.contains), "notes 2")
        XCTAssertEqual(DownloadMover.uniqueName("new.zip", exists: taken.contains), "new.zip")
    }
}
