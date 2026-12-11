# Troubleshooting

Start on the PC: run `Setup-PCStorage.cmd` › **Status**. It shows the shared drives
with their free space, the Macs connected right now, the Bonjour task's state, and
what is keeping the PC awake (`powercfg /requests`).

## The Mac can't find or reach the PC

- **Same network?** Both must be on the same home network (not a guest Wi-Fi).
- **Network profile.** On the PC: Settings › Network & internet › your connection ›
  *Private network*. The setup offers this, but Windows can switch a network back to
  *Public* after a router change. File sharing is blocked on Public networks.
- **Local Network permission (macOS 15+).** System Settings › Privacy & Security ›
  Local Network › turn **PC Storage** on. If it is already on, turn it off and on
  again. Apple's forums report this permission sometimes stops working after a reboot
  or a macOS update.
- **Type the IP address** instead of the name in Settings to rule out name resolution.
  The Windows setup prints the IP address.
- **Third-party antivirus/firewall** on the PC (Norton, McAfee, …) may block port 445
  from the network even when Windows Firewall allows it. Allow "File and Printer
  Sharing" for the home network in that product.

## "The PC refused the account name or password"

- Use the **local account made by the setup** (e.g. `macstorage`), not your Microsoft
  account email, and not your PIN.
- The account name is just `macstorage`. Don't add the PC name in front.
- Forgot the password? Run the setup again: it offers to set a new password for the
  existing account. Then enter it in the Mac app's Settings and click Save.

## A drive won't connect, but others do

- Was the share renamed or removed on the PC? Click **Find Drives** again in Settings.
- Is the drive asleep or disconnected (USB drives)? Check it in File Explorer on the PC.

## Drives disconnect when the Mac or PC sleeps

- **Mac side.** The app reconnects on wake and every 30 seconds. Make sure
  *Reconnect automatically* is on.
- **PC side.** The setup stops the PC from sleeping while the Mac has files open.
  If you chose "Sleep as usual", the PC still sleeps when it is idle. Turn on *Wake
  the PC automatically* in the Mac app.

## Wake-on-LAN doesn't wake the PC

1. Use **Ethernet**. Waking over Wi-Fi rarely works.
2. Test from **Sleep** first, then Hibernate, then Shut down.
3. For Shut down: the setup turns off *Fast Startup*. Also enable *Wake on LAN* /
   *Power on by PCI-E* / *Resume by LAN* in the BIOS/UEFI. Some boards also need
   *ErP / Deep Sleep* turned **off**.
4. Device Manager › your Ethernet adapter › Power Management: "Allow this device to
   wake the computer" and "Only allow a magic packet" both ticked. Advanced tab:
   "Wake on Magic Packet" set to Enabled.
5. Check the wake address in the Mac app matches the PC's **Ethernet** adapter (the
   Windows setup prints it). Wi-Fi and Ethernet have different addresses.

## Transfers are slow

- Use Ethernet on both machines if you can. Wi-Fi is usually the bottleneck.
- SMB signing: see "Optional speed settings" in the README (both sides).
- Turn on "Don't create .DS_Store files on PC drives" and log out and back in.
- Folders with tens of thousands of files are slow to list over any network
  protocol. Group them into sub-folders.

## Safari downloads to the PC drive fail with "cannot move file"

This is a known Safari 18 problem with network drives. Use the app's *Move finished
downloads from ~/Downloads to the PC* option, or download with Chrome or Firefox,
which write straight to the PC drive.

## Hidden `._name` files appear on the PC

Those hold Mac file metadata. They only appear on **exFAT/FAT32** drives, which can't
store that metadata natively. NTFS drives store it in alternate data streams, so no
extra files appear.

## The PC drives don't appear in the Finder sidebar

Finder › Settings › Sidebar › tick **Connected servers** under Locations. See the
README section "Make the drives show up in the Finder sidebar".

## Keychain asks "PC Storage wants to use your confidential information"

This happens after you rebuild the app: the ad-hoc code signature changed, so the
Keychain asks again. Click **Always Allow**.

## Starting over

- Mac: quit the app, then delete `~/Library/Application Support/PCStorage/` and the
  Keychain item "PC Storage: …" (Keychain Access app).
- PC: run the setup › Uninstall, then Full setup again.
