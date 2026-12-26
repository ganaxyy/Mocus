# Locus — install & first teleport

## 1. Sideload the IPA

Install the latest IPA from [Releases](https://github.com/ChrisMack32/Locus/releases) (or build from source) with Feather, SideStore, AltStore, Sideloadly, or LiveContainer.

Bundle ID: `com.chrismack.locus`

### LiveContainer

File pickers often break inside LiveContainer. Do one of the following:

1. Long-press **Locus** in LiveContainer → **Settings** → enable **Fix File Picker**, then try Import again.
2. Share / open the pairing file **into LiveContainer → Locus** (iOS share sheet).
3. Copy the RPPairing plist contents, open Locus → **Paste RPPairing from clipboard** (setup or Settings).

## 2. Pairing

### On iOS 27 — no computer

1. Open Locus → **Settings → Pair on this iPhone** → **Start pairing**.
2. Allow **Local Network** (and Location / Notifications if asked).
3. Leave Locus open. Go to **Settings › Privacy & Security › Developer Mode › Pair with Host**.
4. Pick **Locus** → **Pair**.
5. Enter your **iPhone unlock passcode** first (authorizes pairing).
6. When the second prompt appears, type the **6-digit code** Locus shows (also sent as a notification).
7. Done — RPPairing file is saved on-device.

### On iOS 18–26

1. On a computer, download [idevice_pair](https://github.com/jkcoxson/idevice_pair/releases).
2. Plug in your iPhone, unlock, Trust.
3. Generate an **RPPairing** file (not lockdown / SideStore `.mobiledevicepairing`).
4. AirDrop / Share → Open in **Locus**, **Import**, or **Paste from clipboard**.

## 3. LocalDevVPN

Install [LocalDevVPN](https://apps.apple.com/us/app/localdevvpn/id6755608044), connect it (default tunnel IP `10.7.0.1`).

## 4. Teleport

On Wi‑Fi: drop a pin → **Teleport**. Then joystick / routes / GPX work; the session can continue on cellular.

### No VPN: Hotspot mode

New in 1.3.0. Mocus connects over the phone's own Wi‑Fi or Personal Hotspot address, so LocalDevVPN isn't needed and mobile data stays on. It needs the pairing file from a computer the iPhone trusts:

1. On Windows, copy `C:\ProgramData\Apple\Lockdown\<your iPhone's UDID>.plist`. On a Mac it's in `/var/db/lockdown`.
2. Connect the iPhone by USB. In iTunes, open the iPhone → **File Sharing** → **Mocus** → **Add File…** and pick that file. (Or import it in Settings → **Hotspot mode**.)
3. Open Mocus. It says "Hotspot mode is ready" and moves the file out of the shared folder.
4. Join Wi‑Fi, or turn on **Personal Hotspot**. Nobody has to join it. Then teleport.

The file is a private key for your iPhone: don't post it or send it to anyone. Turn off **Connect without VPN** in Settings to go back to LocalDevVPN.

### No Wi‑Fi: Mobile data mode

1. Mocus → **Settings → Connection mode → Mobile data**.
2. Turn **Wi‑Fi off** and connect **LocalDevVPN**.
3. Turn **mobile data off** (Control Center). iOS won't open the developer tunnel while LocalDevVPN rides on mobile data.
4. Tap the status bar on the map (**Connect with mobile data**) → **Connect**. If data is still on, Mocus waits up to a minute and connects as soon as you turn it off.
5. Turn **mobile data back on**: the open tunnel keeps working, and the map and search load again.
6. Drop a pin → **Teleport**. **Stop** keeps the connection, so you can teleport again any time.

If the connection drops, turn mobile data off briefly and tap **Connect** again; the last spoofed spot is restored.
