# Research notes: why it is built this way

Findings that shaped the design, with sources. Checked in December 2026.

## 1. Protocol: SMB, mounted with Apple's NetFS

- **SMB 3** is built into both systems: Windows serves it, and macOS's own client is what
  Finder's "Connect to Server" uses. No drivers, kernel extensions or FUSE are needed.
  NFS and WebDAV either need extra Windows software or are slower and less
  Mac-friendly. iSCSI would give a "local disk" feel but needs a third-party initiator
  on macOS and can't be shared safely.
- The app mounts with **NetFS** (`NetFSMountURLSync`), the API behind Finder's mounts.
  It passes `nil` as the mount point so macOS picks one under `/Volumes`. Apple DTS
  recommends this ("it is *much* better to let NetFS choose the mount point") and warns
  against hard-coding `/Volumes/<name>`. The app reads the actual path from the
  returned mount points.
  [Apple forum 94733](https://developer.apple.com/forums/thread/94733),
  [NetFS Swift API](https://developer.apple.com/library/archive/releasenotes/General/APIDiffsMacOS10_12/Swift/NetFS.html)
- Options: `UIOption=NoUI` (never show a dialog) and `SoftMount` (failures time out
  instead of hanging). [Community reference of NetFS keys](https://gist.github.com/mosen/2ddf85824fbb5564aef527b60beb4669)
- URLs are built with `URLComponents` so share names with spaces are escaped correctly.
  [Apple forum 773701](https://developer.apple.com/forums/thread/773701)

## 2. Staying connected

- macOS mounts a share once and does **not** restore it after sleep, a Wi-Fi change or
  a server restart. Many reports since Ventura describe SMB shares dropping after wake.
  The classic `autofs`/`auto_smb` approach is reported unreliable on macOS 13+. The
  usual fix, used by paid tools like AutoMounter, is an agent that remounts on wake,
  on network change and on a timer. That is what the app does.
  [ctrl.blog: 5 options for auto-mounting](https://www.ctrl.blog/entry/automount-netshare-macos/),
  [Apple Community](https://discussions-cn-prz.apple.com/thread/255990817),
  [AutoMounter](https://apps.apple.com/app/automounter/id1160435653)
- The app finds mounted shares with `getmntinfo(MNT_NOWAIT)`, which never touches the
  network, and checks liveness with `statfs` under a timeout, so a dead PC can never
  freeze the app.

## 3. Windows account: use a dedicated local account

- Signing in to Windows shares from a Mac with a **Microsoft account** often fails,
  especially when Windows Hello / PIN sign-in is on. The consistently reported fix is a
  separate **local** account. The setup creates one, hidden from the sign-in screen.
  [Microsoft Q&A](https://learn.microsoft.com/en-us/answers/questions/1190726/when-using-windows-hello-pin-how-to-connect-shared),
  [Apple Community](https://discussions.apple.com/thread/255563910),
  [MacRumors](https://forums.macrumors.com/threads/cant-access-smb-from-my-mac-studio-to-my-new-pc.2448157/)
- Shares are created with `New-SmbShare -FullAccess` for that account only. NTFS
  permissions are checked by well-known SIDs, so the check works in any Windows
  language, and only granted (`icacls (OI)(CI)M`) when missing.
  [New-SmbShare](https://learn.microsoft.com/powershell/module/smbshare/new-smbshare),
  [Grant-SmbShareAccess](https://learn.microsoft.com/en-us/powershell/module/smbshare/grant-smbshareaccess)

## 4. SMB signing (speed vs. tamper protection)

- **Windows 11 24H2** Pro/Enterprise/Education require SMB signing both ways by default;
  Home does not. Signing reduces copy speed, more so on fast links. Disabling the
  requirement is a supported trade-off that isn't re-enabled automatically, so the
  setup asks and records the old value for Uninstall.
  [Microsoft: SMB signing](https://learn.microsoft.com/en-us/windows-server/storage/file-server/smb-signing-overview),
  [Microsoft: 24H2 hardening](https://techcommunity.microsoft.com/blog/filecab/smb-security-hardening-in-windows-server-2025--windows-11/4226591),
  [Tuxera on 24H2 performance](https://docs.tuxera.com/docs/latest/kb/fusion-smb-perf-win11-lower)
- On the Mac, Apple documents `signing_required=no` in `/etc/nsmb.conf`, and
  `mc_prefer_wired=yes` for multichannel. Since macOS 15, multichannel can use up to 4
  channels when the NIC supports RSS. The app writes only these two documented keys.
  Community reports of more aggressive tweaks causing corruption on Sequoia are why it
  goes no further.
  [Apple: SMB multichannel](https://support.apple.com/en-om/102010),
  [Apple at SNIA SDC 2024](https://snia.org/sites/default/files/2025-05/SNIA-SDC2024-Suinn-Whats-New-Mac-OSSMB-Client.pdf),
  [Apple Community: Sequoia corruption report](https://discussions.apple.com/thread/255832728?page=2)
- `.DS_Store` on network shares: Apple documents `DSDontWriteNetworkStores`.
  [Apple: SMB browsing](https://support.apple.com/en-us/HT208209),
  [Eclectic Light](https://eclecticlight.co/2025/11/15/explainer-ds_store-files-2/)

## 5. Discovery: Bonjour from Windows without extra software

- Windows doesn't advertise SMB over Bonjour on its own. Windows 10 (1903+) and 11 have
  a built-in mDNS stack with `DnsServiceRegister` / `DnsServiceConstructInstance`.
  Registrations end when the process exits, so the advertiser runs as a startup
  scheduled task. The request structure is kept in unmanaged memory for the life of
  the process.
  [DnsServiceRegister](https://learn.microsoft.com/en-us/windows/win32/api/windns/nf-windns-dnsserviceregister),
  [DNS_SERVICE_REGISTER_REQUEST](https://learn.microsoft.com/en-us/windows/win32/api/windns/ns-windns-dns_service_register_request),
  [DnsServiceConstructInstance](https://learn.microsoft.com/en-us/windows/win32/api/windns/nf-windns-dnsserviceconstructinstance),
  [dns-sd-native (Rust reference)](https://docs.rs/crate/dns-sd-native/0.1.0/source/src/windows/mod.rs)
- A `_device-info._tcp` record with `model=RackMac` gives the PC a server icon in Finder.
  This is the same trick Samba's `fruit:model` uses.

## 6. Power: sleep and Wake-on-LAN

- Windows has a hidden setting, **"Allow sleep with remote opens"**
  (`SUB_SLEEP\d4c1d4c8-d5cc-43d3-b83e-fc51215cb04d`). Set to 0, it stops the PC from
  sleeping while a client has files open. Forum reports say Windows 11 otherwise often
  sleeps during SMB use. `powercfg /requests` shows `srvnet` when SMB is blocking sleep.
  [Microsoft docs](https://learn.microsoft.com/en-us/windows-hardware/customize/power-settings/sleep-settings-allow-sleep-with-open-remote-files),
  [Tech Community](https://techcommunity.microsoft.com/discussions/windows10space/windows-11-goes-to-sleep-even-if-a-fileshare-is-in-use/4463693)
- Wake-on-LAN: enabled with `Set-NetAdapterPowerManagement -WakeOnMagicPacket` plus the
  driver's `*WakeOnMagicPacket`. **Fast Startup** often prevents waking from shutdown, and
  firmware (BIOS/UEFI) settings are also needed for S5.
  [Microsoft: WoL behavior](https://learn.microsoft.com/en-US/troubleshoot/windows-client/setup-upgrade-and-drivers/wake-on-lan-feature),
  [Windows OS Hub](https://woshub.com/wake-on-lan-windows/),
  [Dell WoL guide](https://www.dell.com/support/kbdoc/en-us/000129137/wake-on-lan-wol-troubleshooting-best-practices)
- The Mac sends the magic packet to 255.255.255.255, every interface's broadcast
  address, the PC's /24 broadcast and its last IP address, on UDP ports 9 and 7. The
  PC's MAC address is read from the Mac's ARP cache after "Find Drives", so nobody has
  to type it.

## 7. macOS Local Network privacy (macOS 15+)

- Apps need `NSLocalNetworkUsageDescription` (and `NSBonjourServices` for browsing).
  The first broadcast may fail with `EHOSTUNREACH` until the user allows access, and
  the permission has been reported to reset after reboots or updates. The app tells
  the user exactly where to re-enable it.
  [Apple forum 765285](https://developer.apple.com/forums/thread/765285),
  [Apple forum 792459](https://developer.apple.com/forums/thread/792459),
  [Apple forum 814226](https://developer.apple.com/forums/thread/814226)

## 8. Finder sidebar and Save dialogs

- A mounted SMB volume is a real volume. It shows in the sidebar under *Locations* (and
  in Open/Save dialogs) when Finder › Settings › Sidebar › **Connected servers** is on.
  A developer whose NetFS mounts didn't appear found that shares mounted by hand in
  Finder didn't appear either, which points to that setting, not the API.
  [Apple forum 750197](https://developer.apple.com/forums/thread/750197)
- There's no supported API to add sidebar favorites. `sfltool add-item` was removed in
  10.13, and the old `LSSharedFileList` API is deprecated and crash-prone. So the app
  shows instructions instead of hacking private files.
  [mysides](https://github.com/mosen/mysides),
  [Apple Help: customize the sidebar](https://support.apple.com/guide/mac-help/customize-the-finder-sidebar-on-mac-mchl83c9e8b8/mac)
- `ShowMountedServersOnDesktop` (com.apple.finder) is a long-standing preference for
  showing connected servers on the Desktop.

## 9. Downloads

- Safari 18 has a widely reported problem saving downloads directly to SMB shares (the
  `.download` bundle fails to move at the end), while Chrome and other browsers work.
  Hence two paths: a "PC Downloads" folder for browsers that handle it, and an
  auto-mover from `~/Downloads` that only moves files that have stopped changing.
  [Apple Community](https://discussions.apple.com/thread/255778730),
  [Apple Community](https://discussions.apple.com/thread/255760324)

## 10. Things deliberately *not* done

- **Photos / Music libraries on the network**: Apple says they aren't designed for
  network access, and corruption is reported even inside sparse bundles on SMB.
  [Apple Community](https://discussions-jp-prz.apple.com/thread/255108280),
  [TrueNAS forum](https://www.truenas.com/community/threads/apple-photos-dataset.85975/)
- **Time Machine to Windows**: Apple's Time Machine-over-SMB spec requires the server to
  advertise support via Bonjour and implement specific extensions that Windows' SMB
  server doesn't. Sparse-bundle workarounds exist, with mixed reliability reports.
  [Apple: Time Machine SMB spec](https://developer.apple.com/library/archive/releasenotes/NetworkingInternetWeb/Time_Machine_SMB_Spec/),
  [iMore](https://www.imore.com/how-use-time-machine-backup-your-mac-windows-shared-folder)
- **Spotlight**: Spotlight doesn't index Windows SMB shares. Server-side search
  requires a server that supports it.
  [Jamf community](https://community.jamf.com/general-discussions-2/searching-an-smb-mounted-winodws-share-13941)
- **Pooling drives into one**: possible on Windows with Storage Spaces (erases the disks)
  or by mounting disks into folders of a shared drive. Left as a documented option,
  because each separate drive keeps failures isolated.
  [Microsoft: mount a drive in a folder](https://learn.microsoft.com/en-us/windows-server/storage/disk-management/assign-a-mount-point-folder-path-to-a-drive)
