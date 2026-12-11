import AppKit
import PCStorageCore
import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @StateObject private var browser = ServerBrowser()

    // Editable copy of the settings, kept in an ObservableObject rather than in
    // @State: on newer SDKs @State is a macro whose plugin ships only with full
    // Xcode, so @State would stop the app from building with just the Command
    // Line Tools.
    @StateObject private var form = SettingsForm()

    private var draft: AppConfig { get { form.draft } nonmutating set { form.draft = newValue } }
    private var password: String { get { form.password } nonmutating set { form.password = newValue } }
    private var hasSavedPassword: Bool { get { form.hasSavedPassword } nonmutating set { form.hasSavedPassword = newValue } }
    private var newShareName: String { get { form.newShareName } nonmutating set { form.newShareName = newValue } }
    private var detectedIPv4: String? { get { form.detectedIPv4 } nonmutating set { form.detectedIPv4 = newValue } }
    private var busy: Bool { get { form.busy } nonmutating set { form.busy = newValue } }
    private var findStatus: String? { get { form.findStatus } nonmutating set { form.findStatus = newValue } }
    private var findFailed: Bool { get { form.findFailed } nonmutating set { form.findFailed = newValue } }
    private var saveStatus: String? { get { form.saveStatus } nonmutating set { form.saveStatus = newValue } }
    private var launchAtLogin: Bool { get { form.launchAtLogin } nonmutating set { form.launchAtLogin = newValue } }
    private var dsStoreOff: Bool { get { form.dsStoreOff } nonmutating set { form.dsStoreOff = newValue } }
    private var nsmbApplied: Bool { get { form.nsmbApplied } nonmutating set { form.nsmbApplied = newValue } }
    private var serversOnDesktop: Bool { get { form.serversOnDesktop } nonmutating set { form.serversOnDesktop = newValue } }
    private var tweakStatus: String? { get { form.tweakStatus } nonmutating set { form.tweakStatus = newValue } }
    private var loaded: Bool { get { form.loaded } nonmutating set { form.loaded = newValue } }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                pcSection
                drivesSection
                wakeSection
                downloadsSection
                behaviourSection
                finderSection
                performanceSection
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                if let saveStatus { Text(saveStatus).font(.callout).foregroundStyle(.secondary) }
                Spacer()
                Button("Save & Connect") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.host.trimmingCharacters(in: .whitespaces).isEmpty || draft.username.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(12)
        }
        .frame(minWidth: 560, minHeight: 600)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            draft = model.config
            hasSavedPassword = Keychain.password(host: draft.host, user: draft.username) != nil
            browser.start()
        }
        .onDisappear { browser.stop() }
    }

    // MARK: Sections

    private var pcSection: some View {
        Section {
            HStack {
                TextField("PC name or IP address", text: $form.draft.host, prompt: Text("e.g. DESKTOP-1A2B3C or 192.168.1.20"))
                if !browser.names.isEmpty {
                    Menu("Found on Network") {
                        ForEach(browser.names, id: \.self) { name in
                            Button(name) { draft.host = name }
                        }
                    }
                    .fixedSize()
                }
            }
            TextField("Account", text: $form.draft.username, prompt: Text("the account made by the Windows setup, e.g. macstorage"))
            SecureField("Password", text: $form.password, prompt: Text(hasSavedPassword ? "Saved in Keychain (type to change)" : "Password"))
            HStack {
                Button("Find Drives") { Task { await findDrives() } }
                    .disabled(busy || draft.host.isEmpty || draft.username.isEmpty)
                if busy { ProgressView().controlSize(.small) }
                if let findStatus {
                    Text(findStatus)
                        .font(.callout)
                        .foregroundStyle(findFailed ? .red : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text("Your PC")
        } footer: {
            Text("Run the Windows setup on the PC first (Setup-PCStorage.cmd). It creates the account and shares the drives.")
        }
    }

    private var drivesSection: some View {
        Section {
            if draft.shares.isEmpty {
                Text("Click “Find Drives”, or add a drive by its share name.").foregroundStyle(.secondary)
            }
            ForEach($form.draft.shares) { $share in
                HStack {
                    Toggle(isOn: $share.enabled) { Label(share.name, systemImage: "externaldrive") }
                    Spacer()
                    Button(role: .destructive) {
                        draft.shares.removeAll { $0.name == share.name }
                    } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                }
            }
            HStack {
                TextField("Add a drive by name", text: $form.newShareName)
                Button("Add") {
                    let name = newShareName.trimmingCharacters(in: .whitespaces)
                    guard !name.isEmpty, !draft.shares.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return }
                    draft.shares.append(ShareConfig(name: name))
                    newShareName = ""
                }
            }
        } header: {
            Text("Drives")
        } footer: {
            Text("Each connected drive appears in Finder under Locations, in every Save dialog, and in ~/\(draft.linkFolderName).")
        }
    }

    private var wakeSection: some View {
        Section {
            TextField("PC wake address (MAC)", text: $form.draft.macAddress, prompt: Text("filled in by “Find Drives”, e.g. A4:BB:6D:01:02:03"))
            if !draft.macAddress.isEmpty && MACAddress(draft.macAddress) == nil {
                Text("That doesn't look like a MAC address (six pairs like A4:BB:6D:01:02:03).").font(.caption).foregroundStyle(.red)
            }
            Toggle("Wake the PC automatically when the Mac needs the drives", isOn: $form.draft.wakeOnConnect)
            Button("Send Wake Signal Now") {
                if let mac = MACAddress(draft.macAddress) {
                    let sent = WakeOnLAN.send(mac: mac, lastKnownIPv4: draft.lastKnownIPv4)
                    findStatus = sent ? "Wake signal sent." : "macOS blocked it: allow PC Storage under Privacy & Security › Local Network."
                    findFailed = !sent
                }
            }
            .disabled(MACAddress(draft.macAddress) == nil)
        } header: {
            Text("Wake-on-LAN")
        } footer: {
            Text("Works best when the PC uses Ethernet. Waking from “Shut down” may also need Wake-on-LAN enabled in the PC's BIOS/UEFI.")
        }
    }

    private var downloadsSection: some View {
        Section {
            Picker("Downloads drive", selection: $form.draft.downloadsShare) {
                Text("None").tag("")
                ForEach(draft.shares.filter(\.enabled)) { share in
                    Text(share.name).tag(share.name)
                }
            }
            if !draft.downloadsShare.isEmpty {
                Text("A “Downloads” folder on \(draft.downloadsShare) appears as ~/\(draft.linkFolderName)/\(LinkFolder.downloadsLinkName). Pick it as the download location in Chrome or Firefox (Settings › Downloads), or in any Save dialog.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Show the PC Downloads Folder") {
                    Task {
                        if let url = await model.prepareDownloadsFolder() {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        } else {
                            findStatus = "Save & Connect first, so \(draft.downloadsShare) is connected."
                            findFailed = true
                        }
                    }
                }
                .disabled(model.mountPath(of: draft.downloadsShare) == nil)
                Toggle("Move finished downloads from ~/Downloads to the PC", isOn: $form.draft.autoMoveDownloads)
                if draft.autoMoveDownloads {
                    Stepper(value: $form.draft.autoMoveMinimumMB, in: 0...100_000, step: 100) {
                        Text(draft.autoMoveMinimumMB == 0 ? "Move every finished download" : "Only files of \(draft.autoMoveMinimumMB) MB or more")
                    }
                    Text("Works with every browser, including Safari (which cannot reliably save straight to network drives). Files are moved after they stop changing; the Mac copy is deleted only after the PC copy is checked.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text("Downloads")
        }
    }

    private var behaviourSection: some View {
        Section("Behavior") {
            Toggle("Connect the drives when PC Storage starts", isOn: $form.draft.autoMount)
            Toggle("Reconnect automatically (after sleep, network changes, or a dropped drive)", isOn: $form.draft.autoReconnect)
            Toggle("Open PC Storage when I log in", isOn: $form.launchAtLogin)
                .onChange(of: launchAtLogin) { value in
                    do { try Tweaks.setLaunchAtLogin(value) } catch {
                        tweakStatus = "Could not change login item: \(error.localizedDescription). Move the app to /Applications and try again."
                        launchAtLogin = Tweaks.launchAtLogin
                    }
                }
            Toggle("Keep a folder of links to the drives in my home folder", isOn: $form.draft.linkFolderEnabled)
            if draft.linkFolderEnabled {
                TextField("Folder name", text: $form.draft.linkFolderName)
            }
        }
    }

    private var finderSection: some View {
        Section {
            Button("Show PC Drives in the Finder Sidebar…") { Windows.showSidebarHelp() }
            Toggle("Show connected PC drives on the Desktop", isOn: $form.serversOnDesktop)
                .onChange(of: serversOnDesktop) { value in
                    Task { await model.setShowServersOnDesktop(value) }
                }
        } header: {
            Text("Finder")
        } footer: {
            Text("Changing the Desktop option restarts Finder (open Finder windows reopen).")
        }
    }

    private var performanceSection: some View {
        Section {
            Toggle("Don't create .DS_Store files on PC drives (faster browsing)", isOn: $form.dsStoreOff)
                .onChange(of: dsStoreOff) { value in
                    Task {
                        let ok = await Tweaks.setDSStoreDisabled(value)
                        tweakStatus = ok ? "Saved. Takes effect after you log out and back in." : "Could not change this setting."
                    }
                }
            HStack {
                if nsmbApplied {
                    Label("Recommended SMB settings are active", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Spacer()
                    Button("Restore Original") {
                        do { try Tweaks.restoreNsmb(); nsmbApplied = Tweaks.nsmbApplied; tweakStatus = "Restored. Reconnect the drives to apply." }
                        catch { tweakStatus = error.localizedDescription }
                    }
                } else {
                    Button("Apply Recommended SMB Settings…") {
                        do { try Tweaks.applyNsmb(); nsmbApplied = Tweaks.nsmbApplied; tweakStatus = "Applied. Disconnect and reconnect the drives to use them." }
                        catch { tweakStatus = error.localizedDescription }
                    }
                }
            }
            if let tweakStatus { Text(tweakStatus).font(.caption).foregroundStyle(.secondary) }
        } header: {
            Text("Speed (optional)")
        } footer: {
            Text("The SMB settings stop the Mac from demanding packet signing and prefer Ethernet when both Wi-Fi and Ethernet reach the PC. Asks for your Mac password; your old /etc/nsmb.conf is backed up.")
        }
    }

    // MARK: Actions

    private func currentPassword() -> String {
        if !password.isEmpty { return password }
        return Keychain.password(host: draft.host, user: draft.username)
            ?? Keychain.password(host: model.config.host, user: model.config.username)
            ?? ""
    }

    private func findDrives() async {
        let pass = currentPassword()
        guard !pass.isEmpty else {
            findStatus = "Enter the password first."
            findFailed = true
            return
        }
        busy = true
        defer { busy = false }
        findFailed = false
        findStatus = "Looking for \(draft.host)…"

        var reached: (host: String, ipv4: String?)?
        for candidate in HostNames.candidates(host: draft.host, lastKnownIPv4: draft.lastKnownIPv4) {
            if let result = await Reachability.probe(host: candidate) {
                reached = (candidate, result.ipv4)
                break
            }
        }
        guard let reached else {
            findStatus = "Can't reach \(draft.host). Check the PC is on, the Windows setup finished, and both are on the same network. If macOS asked about Local Network access, allow it."
            findFailed = true
            return
        }

        let listHost = HostNames.isBonjourServiceName(reached.host) ? (reached.ipv4 ?? reached.host) : reached.host
        findStatus = "Signing in…"
        do {
            let names = try await ShareLister.list(host: listHost, user: draft.username, password: pass)
            for name in names where !draft.shares.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                draft.shares.append(ShareConfig(name: name))
            }
            if let ip = reached.ipv4 {
                detectedIPv4 = ip
                draft.lastKnownIPv4 = ip
                if MACAddress(draft.macAddress) == nil, let mac = await ARPLookup.macAddress(for: ip) {
                    draft.macAddress = mac.description
                }
            }
            findStatus = names.isEmpty
                ? "Signed in, but the PC shares no drives with this account. Run the Windows setup's “Add or remove shared drives”."
                : "Found \(names.count) drive\(names.count == 1 ? "" : "s"). Choose which to use, then Save & Connect."
            findFailed = names.isEmpty
        } catch {
            findStatus = error.localizedDescription
            findFailed = true
        }
    }

    private func save() {
        var config = draft
        config.host = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        config.username = config.username.trimmingCharacters(in: .whitespacesAndNewlines)
        config.linkFolderName = config.linkFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        if config.linkFolderName.isEmpty || config.linkFolderName.contains("/") { config.linkFolderName = "PC Storage" }
        if let mac = MACAddress(config.macAddress) { config.macAddress = mac.description }
        if !config.downloadsShare.isEmpty && !config.enabledShares.contains(where: { $0.name == config.downloadsShare }) {
            config.downloadsShare = ""
            config.autoMoveDownloads = false
        }

        let pass = currentPassword()
        if !pass.isEmpty {
            do {
                try Keychain.save(password: pass, host: config.host, user: config.username)
                hasSavedPassword = true
                password = ""
            } catch {
                saveStatus = error.localizedDescription
                return
            }
        }
        model.apply(config: config)
        draft = model.config
        saveStatus = "Saved."
        Task { await model.connectAll(reason: .user) }
    }
}

/// Editable state of the Settings window.
@MainActor
final class SettingsForm: ObservableObject {
    @Published var draft: AppConfig = AppConfig()
    @Published var password: String = ""
    @Published var hasSavedPassword: Bool = false
    @Published var newShareName: String = ""
    @Published var detectedIPv4: String? = nil
    @Published var busy: Bool = false
    @Published var findStatus: String? = nil
    @Published var findFailed: Bool = false
    @Published var saveStatus: String? = nil
    @Published var launchAtLogin: Bool = Tweaks.launchAtLogin
    @Published var dsStoreOff: Bool = Tweaks.isDSStoreDisabled()
    @Published var nsmbApplied: Bool = Tweaks.nsmbApplied
    @Published var serversOnDesktop: Bool = AppModel.showsServersOnDesktop
    @Published var tweakStatus: String? = nil
    @Published var loaded: Bool = false
}

/// Explains how to make the PC drives appear in the Finder sidebar. macOS offers
/// no supported way for an app to change the sidebar, so this takes one minute by hand.
struct SidebarHelpView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Show your PC drives like any other disk").font(.title2).bold()
                Text("Every connected PC drive is a real volume on your Mac, just like an external disk. Make Finder list it:")

                step(1, "Open Finder Settings", "In Finder choose Finder › Settings… (⌘,) and click Sidebar.")
                step(2, "Turn on “Connected servers”", "Under Locations, tick Connected servers. Your PC drives now appear in the sidebar of every Finder window and every Open/Save dialog, with free space and an Eject button.")
                step(3, "Optional: add the PC Storage folder to Favorites", "Drag the “PC Storage” folder from your home folder into the Favorites section of the sidebar. It holds a link to every PC drive (and “PC Downloads”), even while they are disconnected.")
                step(4, "Optional: show the drives on the Desktop", "In PC Storage Settings, turn on “Show connected PC drives on the Desktop”, or tick Connected servers under Finder Settings › General.")

                HStack {
                    Button("Open Finder") {
                        NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser)
                    }
                    Button("Reveal PC Storage Folder") {
                        let url = LinkFolder.url(name: AppModel.shared.config.linkFolderName)
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
                Text("Tip: in a browser's or app's Save dialog, PC drives are listed under Locations once step 2 is done.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(24)
        }
    }

    private func step(_ number: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.headline)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.accentColor.opacity(0.15)))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
