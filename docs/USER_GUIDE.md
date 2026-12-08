> **English** | [简体中文](zh-CN/USER_GUIDE.md)

# nnStream User Guide & FAQ

## 1. Windows Host Installation & Tray Controls

### Installation
Run `nnStream-Host-Setup-<version>-x64.exe` as Administrator:
- **Core (Required)**: Installs `nnstream-host.exe` to `C:\Program Files\nnStream\`, opens inbound Windows Firewall rules (`TCP 48990` / `UDP 48991`), and registers the auto-start `nnStreamService` and system tray app.
- **Virtual Display Driver (Recommended)**: Installs WHQL-signed **ZakoVDD** — ideal for headless PCs or running an independent 4K/5K 120Hz HDR display separate from your physical monitor.
- **Steam Virtual Audio (Recommended)**: Enables Steam's local WHQL-signed virtual audio driver (`Steam Streaming Speakers`) for muting host speakers and playing audio on PCs without a physical sound card. Skipped if Steam is not installed; **VB-CABLE** is also auto-detected.
- **Virtual Gamepad Driver (Optional)**: Installs WHQL-signed **ViGEmBus** for virtual Xbox 360 controller passthrough.

### System Tray Status Dot
The bottom-right status dot on the tray icon shows live host state:
- **Green**: Ready and waiting for a Mac client
- **Blue**: Actively streaming
- **Grey**: Host service stopped

Click the tray icon to **Copy Local IP**, toggle **Start at Boot**, **Restart / Stop Service**, **Open Log File**, or switch **Language / 语言**. When relevant, **Restore Original Display**, **Restore Default Audio Device**, and **Enable Local Steam Virtual Audio** also appear automatically.

### Uninstallation
Uninstall **nnStream Host** from Windows **Settings → Apps → Installed apps**. The uninstaller automatically stops and removes the service, firewall rules, and program files.

---

## 2. macOS Client Setup & Recommended Settings

### Installation & Permissions
1. Open `nnStream-<version>-arm64.dmg` and drag `nnStream.app` into **Applications**.
2. If macOS Gatekeeper blocks the unsigned build, run once in Terminal:
   ```bash
   xattr -cr /Applications/nnStream.app
   ```
3. Allow **Local Network** permission on first connect.
4. All client settings (resolution, FPS, bitrate, FEC, HDR, input toggles, and UI language) are saved automatically. You can switch languages anytime from the top-right globe menu.

### Recommended Settings

| Network Environment | Resolution / FPS | Bitrate | FEC Redundancy |
| :--- | :--- | :--- | :--- |
| Wired 1GbE / 2.5GbE / 10GbE LAN | 4K or 5K @ 120Hz | 150 – 250 Mbps | Light (10%) or Off (0%) |
| Strong Wi-Fi 6E / Wi-Fi 7 | 2K or 4K @ 60–120Hz | 60 – 120 Mbps | Light (10%) – Enhanced (15%) |
| Congested / Noisy Wi-Fi | 1080p or 2K @ 60Hz | 30 – 60 Mbps | Strong (20%) |

---

## 3. Troubleshooting (FAQ)

### Q1: Connection times out from macOS
1. Verify both machines are on the same LAN and the Windows tray icon shows a **green** dot.
2. Check that Windows Firewall (and any third-party security suite) allows `TCP 48990` and `UDP 48991`.
3. On macOS, verify `nnStream` is enabled under **System Settings → Privacy & Security → Local Network**.

### Q2: Port 48990 or 48991 is already in use
Run in an elevated Windows PowerShell to check active bindings or Hyper-V / WSL excluded port ranges:
```powershell
netstat -ano | findstr "48990 48991"
netsh int ipv4 show excludedportrange protocol=tcp
```

### Q3: Physical monitor doesn't wake up immediately after disconnecting
To avoid Windows 11 auto-hide taskbar glitches during quick reconnects, the virtual display stays warm for **5 minutes** before automatically restoring your original display layout. To restore immediately, click the tray icon and choose **Restore Physical Display Now**.

### Q4: Is nnStream safe for anti-cheat games?
Yes. `nnStream` exclusively uses Microsoft WHQL-signed drivers (ZakoVDD and ViGEmBus) and **never requires Windows Test Signing Mode**.

### Q5: Where are log files located?
- **Windows Host**: Click **Open Log File** in the tray menu (`C:\Program Files\nnStream\host.log` and `service.log`).
- **macOS Client**: Click **Stream → Open Log File** in the menu bar (`~/Library/Logs/nnStream/client.log`).

### Q6: My Mac display doesn't support HDR (or colors look washed out)
Simply uncheck **Enable 10-bit HDR** in the macOS client before connecting to switch to standard **SDR mode** — it supports full resolution and refresh rates with accurate colors. If Windows itself does not have HDR enabled (or the GPU only supports 8-bit encoding), the host also falls back to SDR automatically.

### Q7: Host speakers still play audio, or there is no sound on a VM / PC without a sound card
**Mute host audio during stream** is enabled by default on macOS. `nnStream` switches Windows playback to a virtual audio device while streaming and restores your original device on disconnect (including automatic recovery after crashes).

If it is not active, set up a virtual audio device:
1. **Steam installed**: Keep **Enable Local Steam Virtual Audio Driver** checked in the installer, or click **Enable Local Steam Virtual Audio** in the tray menu if Steam was installed later (WHQL-signed, no reboot needed).
2. **No Steam**: Install **VB-CABLE** — the host detects it automatically.
3. **Older games**: A few older games launched before streaming may not follow device switches; restart the game if needed.
