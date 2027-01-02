# Local Storage Assistant (v1.0.0 BETA)

A portable, zero-dependency **Windows 10/11** storage scanner and safe cleanup tool with a single-page browser dashboard — built with **Windows PowerShell 5.1** and plain HTML/CSS/JS.

No installation, no .NET SDK, no cloud uploads, and no background Windows services required.

> Developed by **TechDevoteeIndia** · **[⬇ Download Latest Release (ZIP)](https://github.com/techdevoteeIndia/LocalStorageAssistant/releases/latest)**

---

## Features

- **Portable & plug-and-play:** Run from any folder, drive (`C:`, `D:`, etc.), or USB pen drive.
- **4-Level Guided Cleanup Dashboard:**
  - **Level 1 — Quick & Safe Caches** *(Green)*: Windows User Temp (`>24h` or all unlocked), Recycle Bin, npm cache, pip cache, Gradle cache, and Windows Update Download Cache *(requires Admin)*.
  - **Level 2 — App Leftovers & Browser Caches** *(Blue)*: Adobe Acrobat WebView2 cache, Adobe installer/ARM temp payloads, `*-updater` folders, and Chrome/Edge/Firefox HTTP caches *(never deletes bookmarks, history, or passwords)*.
  - **Level 3 — Developer Tools** *(Brown)*: Android SDK system images (auto-detects active AVDs and protects them), SDK temp/download staging, orphaned Python leftovers after uninstall, and user `.cache`.
  - **Level 4 — Storage & App Audit** *(Red)*: Top `AppData\Local` folders, large files (≥ 250 MB) in user folders, and Microsoft Store / Appx packages (with safe uninstall for non-system user apps).
- **Clear safety & recommendation tags** on Levels 2–4 (`Recommended to remove`, `Optional`, `Not removable from here`).
- **Live progress for both Scanning & Deleting** (powered by an async PowerShell Runspace + built-in C# `FastScanner`).
- **Seamless privilege switching:** Starts as Standard user; switch between **`Restart as Admin`**, **`Restart as Standard`**, and **`Restart helper`** right in the UI — reloads the **same browser tab** and runs PowerShell silently in the background.
- **History & SSD Value Savings page:** Tracks all-time GB saved per PC (`%LOCALAPPDATA%\LocalStorageAssistant\history.json`) with independent 2026–27 regional 1 TB NVMe SSD value estimates for **Amazon.com (USD)** and **Amazon.in (INR)**.
- **Dark & Light mode** (defaults to Dark mode; toggle at top left).
- **Dynamic OS drive detection:** Uses `$env:SystemDrive`, `$env:WINDIR`, `$env:LOCALAPPDATA`, `$env:USERPROFILE`, and `$env:TEMP` — zero hardcoded usernames or drive letters.

---

## How to Run

1. Download or clone this repository into any folder (or copy the 3 core files to a USB pen drive).
2. Double-click **`Start-LocalStorageAssistant.bat`**.
3. The PowerShell helper starts silently in the background and opens the dashboard in your default browser.
4. Click **`Scan All Levels`** (or scan any individual Level card).
5. To clear system caches like **Windows Update Download Cache**, click **`Restart as Admin`** in the top bar and approve the Windows UAC prompt.
6. When finished, click **`Stop helper`** in the top-right corner of the dashboard (or before ejecting a USB drive).

---

## Files

| File | Purpose |
| --- | --- |
| `Start-LocalStorageAssistant.bat` | Launches the helper silently in the background |
| `Start-LocalStorageAssistant.ps1` | Local loopback-only PowerShell 5.1 HTTP server, fast scanner, and safe cleaner |
| `index.html` | Self-contained single-page Web UI (Dashboard + History & Savings) |

---

## Safety & Privacy

- **100% local:** Listens strictly on `127.0.0.1` with a random per-session `X-Local-Token`.
- **Allowlist-only cleanup:** The browser can only trigger cleanup or open folders for verified target IDs discovered by the local PowerShell scanner — never arbitrary paths.
- **Resilient deletion:** Skips locked/in-use files safely, clears read-only attributes, removes empty subfolders, and tracks exact bytes freed.
- **Protected by default:** Never auto-deletes `WinSxS`, Windows Installer, browser profiles/logins, active Android AVD images, active Python installs, or system Store apps.
- **Per-PC local history:** Saved outside the app folder in `%LOCALAPPDATA%\LocalStorageAssistant\history.json` (and startup error logs in `%TEMP%\LocalStorageAssistant-startup-error.log`).

---

## Notes

- **Status:** `v1.0.0 BETA` — always review selected items before clearing, especially in Levels 2–4.
- **Requirements:** Windows 10 or Windows 11 with built-in Windows PowerShell 5.1.
- **SSD Value Estimate:** Uses independent regional 2026–27 averages for 1 TB PCIe Gen4 NVMe M.2 SSDs (`~$75` on Amazon.com, `~₹8,200` on Amazon.in; not FX-converted). Actual prices vary by model, seller, sales, and taxes.

---

## Support

If this tool saved you space and time, you can optionally support it with a ** tip** via the **♥ Sponsor** button at the top of this page.

---

## License

MIT License — see [LICENSE](LICENSE).
