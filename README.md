# PC Storage for Mac

Use your Windows PC's drives as storage for your Mac (for example a Mac mini with a
small internal disk). The PC's drives show up on the Mac as real disks: in the
Finder sidebar, in every Save dialog, and in a `~/PC Storage` folder. They stay
connected on their own after sleep or a network change, and the Mac can wake the PC
when it needs them.

```
 Windows PC                                   Mac
 ┌───────────────────────────┐   home network  ┌────────────────────────────────────┐
 │ D:  E:  F:  (+ C:\PCStorage)│◀── SMB 3 ────▶│ Finder ▸ Locations: Media, Games…  │
 │ Windows file sharing        │                │ ~/PC Storage/Media → /Volumes/Media │
 │ Bonjour advert (_smb._tcp)  │── mDNS ──────▶│ PC Storage menu bar app             │
 │ Wake-on-LAN enabled NIC     │◀─ magic packet │  · connects / reconnects / wakes    │
 └───────────────────────────┘                └────────────────────────────────────┘
```

It has two parts:

| Part | Where | What it does |
|---|---|---|
| **Windows setup** (`windows/`) | PC | One-time wizard: creates a dedicated account, shares the drives you pick, sets up the firewall, sleep and Wake-on-LAN, and advertises the PC over Bonjour. Has Status and Uninstall entries. |
| **PC Storage app** (`mac/`) | Mac | Menu bar app: mounts the drives, keeps them connected, wakes the PC, shows free space, keeps the `~/PC Storage` folder, moves downloads to the PC, and offloads big folders. |

It uses SMB, the file-sharing protocol that both macOS and Windows have built in. No
extra drivers, kernel extensions, FUSE layers or subscriptions are involved, and
nothing is installed on the PC except one small scheduled task for Bonjour.

---

## 1. Set up the Windows PC (about 5 minutes)

1. Copy the `windows` folder to the PC.
2. Double-click **`Setup-PCStorage.cmd`** and allow the administrator prompt.
3. Choose **1) Full setup**. It asks you, step by step:
   - **Account for the Mac.** It creates a local account (default `macstorage`) with
     a password you choose. A separate local account is the reliable option: signing
     in from a Mac with a Microsoft account often fails, especially when Windows Hello
     or a PIN is used to sign in. The account is hidden from the Windows sign-in screen.
   - **Drives to share.** Pick the drives and the name each one gets on the Mac. That
     name is what Finder shows. The Windows drive (C:) is never shared whole; you can
     share a `C:\PCStorage` folder instead.
   - **Network.** Marks your home network as *Private* if needed, and allows SMB only
     from your local network.
   - **SMB signing.** On Windows 11 24H2 Pro/Enterprise, signing is required by default.
     It protects against tampering but slows large copies. You choose; the default
     keeps it on.
   - **Power.** Choose "never sleep while plugged in" or "sleep and let the Mac wake
     it". Either way the PC won't go to sleep while the Mac has files open, and
     Wake-on-LAN is enabled on the Ethernet adapter. Fast Startup is turned off
     (optional) so the PC can also be woken from Shut down.
   - **Bonjour.** Installs a scheduled task so the Mac finds the PC automatically.
4. At the end it prints the PC name, IP address and account. These are also saved in
   `C:\ProgramData\PCStorage\connection-info.txt`.

> **Tips.** Connect the PC with an **Ethernet cable** for speed and reliable
> wake-up. In your router, give the PC a fixed IP address (a "DHCP reservation").
> To wake the PC from *Shut down*, also enable "Wake on LAN" / "Power on by PCI-E" in
> its BIOS/UEFI.

Run the same `.cmd` later to add or remove drives, see who is connected, or uninstall.
Uninstalling stops sharing and undoes the changes. Your files are never touched.

## 2. Install the app on the Mac

Requirements: macOS 13 Ventura or later, and Apple's free Command Line Tools
(`xcode-select --install`) or Xcode 15+.

```bash
cd mac
```

```bash
./build.sh --install
```

This builds **PC Storage.app**, copies it to `/Applications` and opens it. A drive icon
appears in the menu bar. Building on your own Mac is the smoothest route: the app is
signed for that Mac and opens without warnings.

Alternative: every push builds a zipped app in GitHub Actions (*Actions › Build ›
Artifacts › PC-Storage-mac*). That copy isn't notarized, so macOS blocks it the first
time. Open it once, then go to **System Settings › Privacy & Security** and click
**Open Anyway**.

Then, in the **Settings** window (it opens automatically the first time):

1. **Your PC.** Pick the PC from *Found on Network*, or type its name or IP address.
   Enter the account and password from the Windows setup.
2. Click **Find Drives**. The app signs in, lists the shared drives and fills in the
   PC's wake address (MAC) by itself.
3. Tick the drives you want and click **Save & Connect**.
4. When macOS asks whether *PC Storage* may find devices on your local network, click
   **Allow**. Wake-on-LAN and discovery need this.
5. Turn on **Open PC Storage when I log in**.

### Make the drives show up in the Finder sidebar

Every connected PC drive is a real volume, like an external disk, with its name,
free space and an Eject button. To have Finder list it:

- **Finder › Settings… › Sidebar → tick "Connected servers"** (under Locations). The
  drives then appear in every Finder window **and every Open/Save dialog**.
- Optional: drag the **PC Storage** folder from your home folder into **Favorites**.
- Optional: in the app's Settings, turn on **Show connected PC drives on the Desktop**.

macOS has no supported way for an app to change the sidebar (the old `sfltool add-item`
command was removed in macOS 10.13). The app's *Show PC Drives in Finder Sidebar…*
window walks you through these steps.

## 3. Everyday use

- **Saving files.** In any app's Save dialog, choose a PC drive under *Locations*, or
  go to `~/PC Storage/<drive>`.
- **Big downloads straight to the PC.** In Settings › Downloads, pick a drive. A
  `Downloads` folder is created on it and shown as `~/PC Storage/PC Downloads`.
  - **Chrome / Firefox / Edge:** set it as the download folder (or have the browser
    ask where to save each file). Files go straight to the PC.
  - **Safari:** Safari 18 often fails at the end of a download saved directly to a
    network drive ("cannot move file"). Instead, turn on **Move finished downloads from
    ~/Downloads to the PC**, optionally only for files over a size you choose. The app
    waits until the file stops changing, copies it, checks the copy's size, then removes
    the Mac copy. Partial downloads (`.download`, `.crdownload`, `.part`, …) are never
    touched. Downloads land on the Mac first, so there must be room for the file there
    temporarily.
- **Free up space: Offload a folder.** From the menu: *Offload a Folder to the PC…*.
  Pick a folder, for example `~/Movies/2023 Projects`. The app copies it to the PC,
  verifies every file, moves the original to the Trash, and leaves a link in its place.
  Paths and apps keep working while the drive is connected. *Bring Back* reverses it.
  For safety it refuses: `~/Library`, iCloud Drive folders, Photos/Music/TV/iMovie/Final
  Cut libraries (Apple doesn't support those on network drives), app bundles, and whole
  top-level folders like `Documents` (folders inside them are fine).
- **The PC is asleep?** Click *Wake PC* or *Connect All*. With "Wake the PC
  automatically" on, the app also wakes it at login and when the Mac wakes up.

### What the app does in the background

- Connects the enabled drives at login.
- Reconnects after the Mac wakes, when the network comes back, and every 30 s if a
  drive dropped. It backs off up to 5 minutes while the PC is unreachable. Drives you
  eject by hand stay ejected until you connect them again.
- Mounts with **soft** semantics, so a vanished PC makes file operations fail after a
  timeout instead of freezing Finder. A drive that stops answering for about 90 s is
  force-ejected and remounted when the PC is back.
- Tries the PC by `name.local` (Bonjour), by plain name (router DNS), by Bonjour
  service, and by its last known IP address, so a changed IP address doesn't break it.
- Keeps the password in your login **Keychain**, never in a file.

## 4. Optional speed settings (Mac)

In Settings › Speed:

- **Don't create .DS_Store files on PC drives.** Sets Apple's documented
  `DSDontWriteNetworkStores` preference.
- **Apply recommended SMB settings.** Writes `/etc/nsmb.conf` with `signing_required=no`
  and `mc_prefer_wired=yes` (asks for your Mac password, backs up any existing file,
  and *Restore Original* undoes it). The Mac stops *demanding* signing; if the PC still
  requires it, signing is still used. For the full speed gain, also answer "yes" to the
  signing question in the Windows setup. Only do that on a home network you trust.

## 5. What this does not do (and why)

| Wish | Status |
|---|---|
| **Time Machine to the PC** | Not automated. Windows does not advertise the Time Machine SMB extensions Apple requires, so it only works through a manually created sparse bundle, and people report mixed reliability. Use a USB disk, a NAS, or another Mac for Time Machine. |
| **Photos / Music library on the PC** | Refused by Offload. Apple says these libraries aren't designed for network volumes, and reports of corrupted libraries exist. Keep them on the Mac (or an external SSD) and back them up to the PC. |
| **Spotlight search of PC drives** | Finder can search the drive's file names inside a PC drive window, but Spotlight does not index Windows SMB shares. |
| **One big merged drive** | Each PC drive is its own volume. To get one large pool on the PC, combine disks with Windows *Storage Spaces* first (this erases them), then share the pool. Or mount extra disks into folders of a shared drive (Disk Management › "Mount in the following empty NTFS folder"). |
| **Away from home** | Built for the home network. For remote access, use a VPN such as Tailscale or WireGuard into your home network. Never expose SMB (port 445) to the internet. |

## Project layout

```
windows/Setup-PCStorage.cmd      double-click launcher (asks for admin)
windows/PCStorage-Setup.ps1      setup wizard / status / uninstall (Windows PowerShell 5.1)
windows/PCStorage-Advertise.ps1  Bonjour advertiser (Windows DNS-SD API), run as a task
mac/Package.swift                Swift package (macOS 13+)
mac/Sources/PCStorageCore/       platform-independent logic, unit-tested
mac/Sources/PCStorage/           the menu bar app (SwiftUI, NetFS, Network, Security)
mac/Tests/                       unit tests (swift test)
mac/build.sh                     builds and installs PC Storage.app
docs/RESEARCH.md                 findings behind each design decision, with sources
docs/TROUBLESHOOTING.md          common problems and fixes
```

See [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) if something doesn't connect.
