# MacCare 2.6.1 — Native macOS System Health, Cleanup, Uninstaller & Malware Suite

**MacCare** is a lightweight (~2.7 MB), 100% native SwiftUI macOS utility.

It performs **read-only diagnostics first**, dynamically adapts to the Mac hardware it runs on, never runs persistent background bloatware, and moves cleaned items safely to your **macOS Trash** so you always have a rollback path before emptying Trash.

![MacCare Overview Dashboard](docs/screenshots/overview-dashboard.png)

![MacCare Cleanup & System Junk](docs/screenshots/cleanup-system-junk.png)

---

## What's New in 2.6.1

- **Fixed v2.6 Startup Hang & Memory Leak (`MacCareApp.swift`):** Replaced SwiftUI's `MenuBarExtra(isInserted:)` scene (which triggered an infinite `AppGraph` / `NSStatusBarButton` layout loop on macOS `27.2.1`) with an AppKit `NSStatusBar.system.statusItem` + lazy `NSPopover` controller (`MenuBarMonitorController`) outside `App.body`.
- **Thread-Safe App & Architecture Inspection (`SystemScanner.swift`, `Models.swift`, `ContentView.swift`):** Moved `NSWorkspace.shared.runningApplications` snapshotting to `@MainActor` before `Task.detached`, replaced off-thread `Bundle(path:)` calls with direct `Info.plist` + Mach-O header parsing (`machOArchitectures`), added `ProcessSummary.isGUIApp` to remove inline AppKit calls from `View.body`, and made `overviewSection` `ForEach` IDs legacy-safe.
- **Fast, TCC-Safe Startup Scan & Async `MalwareScanner.init()` (`SystemScanner.swift`, `MalwareScanner.swift`, `ContentView.swift`):** Removed automatic startup `du -sk` over `~/Library/Mobile Documents`, `~/Library/Containers/*`, and `~/Library/Application Support/*`; added bounded `fastDirectorySizeBytes` for startup caches; added an opt-in **"Scan Large App Containers & Support..."** button (excluding `com.apple.*` containers); and moved `MalwareScanner.init()` rule/version checks into `Task.detached`.
- **Expanded Verification (`89/89` unit test checks):** Added tests in `CoreLogicTests.swift` for `ProcessSummary.isGUIApp` decoding, Mach-O architecture inspection, and startup/Apple-container exclusions.

### Earlier Highlights (2.6)

- **7 High-Severity Stability, Safety & Security Fixes:**
  - **Safer App Uninstaller (`AppUninstaller.swift`):** Strict boundary-delimited matching with generic/short-name guardrails prevents false-positive matches on unrelated apps/daemons, and a `scanGeneration` race guard ensures rapid switching never uninstalls the wrong app.
  - **Deadlock-Free Network & Malware Scanners (`NetworkPrivacyMonitor.swift`, `MalwareScanner.swift`):** Eliminated unread stderr pipe deadlocks; isolated YARA `stdout` parsing so file-permission errors no longer trigger false `CRITICAL` malware findings; fixed combined cloud YARA feed validation; checked `codesign --verify` exit codes across custom `.app` targets and `/Applications`; and assembled signature tokens at runtime so compiled binaries never trip Apple `XProtect_MACOS_SOMA_C`.
  - **Trap-Free Screen Cleaner (`ScreenCleanerManager.swift`):** Added global `⌘ + Esc` monitoring and automatic exit on focus loss (`didResignActiveNotification`) so overlays never trap your displays.
  - **Non-Blocking Touch ID Elevation (`TouchIDManager.swift`):** Moved `NSAppleScript` execution off `@MainActor` and automatically falls back from `sudo -S` to `NSAppleScript` when fingerprint auth is unavailable (e.g., clamshell mode).
- **7 MacBook Air Optimizations:**
  - **Memory, Swap & Top-RAM Consumers:** Tracks dynamic page size, swap usage, `memorystatus_vm_pressure_level`, swapouts delta, and top RSS processes with a safe **Quit** button for user GUI apps.
  - **Fanless Thermal, Power & Battery Telemetry:** Monitors `ProcessInfo.thermalState`, Low Power Mode, sleep-preventing assertions, Battery `tcpkeepalive`, LaunchAgent `Running`/`KeepAlive` badges, and IOKit `AppleSmartBattery` temperature (°C) & raw vs. design mAh.
  - **SSD Low-Headroom Guard & Blind-Spot Cleanup:** Alerts below 20 GB strict free SSD, reads optional `smartctl` NVMe wear, dynamically scans `~/.cache/*` (`>= 25 MB`), adds Xcode `Archives`/`Previews`/DeviceSupport, Chrome `Code Cache`/`Service Worker`, VM/Docker/iCloud stores, and audits oversized (`>= 250 MB`) containers.
  - **Apple Silicon Audit, Real macOS Updates & Opt-In Menu Bar Monitor:** Detects Rosetta 2 processes & Universal vs. Intel-only apps, checks `/Library/Preferences/com.apple.SoftwareUpdate.plist`, supports Daily/Weekly smart threshold alerts, and adds an opt-in lightweight Menu Bar monitor (disabled by default for 0 MB idle RAM).
- **Expanded Unit Tests (`82/82` checks):** Added `CoreLogicTests.swift` and `TouchIDManagerTests` fallback coverage.

### Earlier Highlights (2.5)

- **Single-prompt Touch ID & in-process `NSAppleScript` elevation.** Eliminated double-prompting on privileged actions: when `/etc/pam.d/sudo_local` (`pam_tid.so`) is active, MacCare elevates directly via single-prompt Touch ID with zero password entry; otherwise it uses in-process `NSAppleScript` so `SecurityAgent` attributes the request directly to `MacCare.app` and caches the authorization right in-process.
- **Interactive Terminal helper & live status sync for `sudo` Touch ID.** Because macOS 27's `kTCCServiceSystemPolicySysAdminFiles` blocks background AppleScript helpers from modifying `/etc/pam.d/`, **Enable Touch ID for Sudo** now launches a self-cleaning interactive Terminal helper, verifies `/etc/pam.d/sudo_local` (`0444`, `root:wheel`) on disk, and updates the **Configured & Active** badge live (as well as whenever MacCare regains focus).
- **Automatic `Apple Development` code signing.** `build_app.sh` automatically signs `MacCare.app` with an `Apple Development` certificate from Keychain when available (or `CODESIGN_IDENTITY`), gracefully falling back to ad-hoc signing (`-`) on Macs without one.
- **Expanded unit tests (`54/54` checks).** Added test coverage in `TouchIDManagerTests.swift` for `NSAppleScript` source escaping, `-128` cancel/error parsing, and PAM Terminal helper generation.

### Earlier Highlights (2.4)
- **UDP in Network Monitor:** `LsofParser.swift` surfaces UDP listeners and flows alongside TCP (filtering unbound `*:*` sockets).
- **Verified Duplicate Finder:** Full-content `SHA-256` confirms candidate matches before pre-selecting copies.
- **Verified Admin Uninstalls:** Unique per-item Trash names (`mv -n`) and verified removal counts.

See [Releases](https://github.com/ChipGillespie/MacCare/releases) for full version history.

---

## Features (11 Built-In Modules)

1. **Overview Dashboard**
   - Dynamically detects your Mac model and Apple Silicon chip (`SPHardwareDataType`), displaying a live SSD storage gauge (**Available**, **Strict Free**, and **Purgeable Space / Local Snapshots**), Battery Health (Maximum Capacity %, Cycle Count, Condition), Unified Memory breakdown, and top CPU/RAM processes.
2. **Cleanup & System Junk**
   - **Purgeable Space & Time Machine Snapshots:** Identifies APFS purgeable space and local Time Machine snapshots (`tmutil`), with options to either **keep the most recent snapshot and delete older ones** or **delete all local snapshots** to reclaim gigabytes of space immediately.
   - **AI Clutter & Intelligence Caches:** Apple Intelligence Flow caches, Visual Intelligence / Neural Engine E5 bundles, Google Gemini caches, Codex, Ollama (`~/.ollama`), and HuggingFace (`~/.cache/huggingface`).
   - **Developer & Xcode Caches:** `iOS DeviceSupport`, `CoreSimulator`, and `DerivedData`.
   - **System Junk, App Caches & Logs:** Dynamic `~/Library/Caches` scanner (CloudKit, app/service caches, Sentry crash caches), Homebrew download caches (`brew cleanup --prune=all`), Google/Chrome caches, GeoServices caches, Saved Application State, and User Logs.
   - **Mail & Messages Attachments:** Apple Mail downloaded attachments and iMessage media attachments.
   - **Trash Bins:** Inspect and empty `~/.Trash`.
3. **Space Lens — Interactive Storage Visualizer**
   - Visual proportional space breakdown bar, color-coded legend, interactive breadcrumb navigation, quick root presets (`~`, `~/Library`, `/Applications`, `~/Downloads`, `~/Projects`, or any custom directory), and 1-click folder drill-down with safe **Reveal in Finder** and **Move to Trash** actions.
4. **Large & Duplicate Files Finder**
   - **Large Files:** Scan `Downloads`, `Documents`, `Movies`, `Music`, `Pictures`, `Desktop`, and `Projects` with a configurable size filter (`> 10 MB`, `> 25 MB`, `> 100 MB`, `> 500 MB`).
   - **Exact Duplicates:** Fast two-pass size + `SHA-256` cryptographic fingerprint scanner that groups 100% identical files and automatically keeps the original unselected while selecting duplicate copies for safe removal.
5. **App Uninstaller (AppCleaner Style)**
   - Deep-scans any installed `.app` across `/Applications` and `~/Applications` to locate all associated **macOS Login Items (`System Events`)**, embedded `Contents/Library/LoginItems` helpers, `Application Support` folders, `Containers`, `Group Containers`, `Caches` (including nested crash caches), `Preferences (.plist)`, `Saved State`, `LaunchAgents`, `LaunchDaemons`, `PrivilegedHelperTools`, and `Receipts`.
   - Gracefully quits the app, removes lingering Login Items, unloads background daemons/helpers, and moves all selected items to Trash.
6. **App Updater & Version Checker**
   - Checks **Homebrew GUI Casks**, **Homebrew CLI Formulae**, and **Sparkle (`SUFeedURL`)** release feeds across `/Applications`, with 1-click update buttons.
7. **Malware Scanner (Apple XProtect YARA + Open-Source YARA + Codesign)**
   - Combines the open-source **YARA** engine (`/opt/homebrew/bin/yara`) with **Apple's official `XProtect.yara` & `XPScripts.yr` signatures** (580+ official Apple rules), **Community macOS Threat Intelligence YARA rules** (targeting modern macOS infostealers like AMOS, Poseidon, fake password prompts, and droppers), and **Apple Gatekeeper / `codesign` verification**.
   - Includes a **1-Click "Update Threat Definitions"** button to sync live cloud YARA feeds and verify XProtect updates.
8. **Network & Port Monitor • macOS Privacy Audit**
   - **Active Network & Listening Ports:** Lists all listening server ports (`LISTEN`, flagging LAN-exposed `*` / `0.0.0.0` bindings vs. localhost-only) and live outbound `ESTABLISHED` connections with full binary path resolution (`proc_pidpath`).
   - **Firewall & App Privacy Audit:** Audits the macOS Application Firewall (`socketfilterfw`), active System Extensions (`systemextensionsctl`), user TCC permissions (`TCC.db`), and app hardware/privacy capabilities across `/Applications` (Camera, Microphone, Screen Recording, Automation, Bluetooth, Location, and Disk Access), with 1-click deep links to macOS Privacy & Security settings.
9. **Security, Touch ID & Login Items Audit**
   - Verifies **System Integrity Protection (SIP)**, **Gatekeeper**, and **XProtect / XProtectPayloads** versions.
   - **Touch ID for Privileged Tasks:** Detects biometric sensor hardware (`LocalAuthentication`) on Macs with fingerprint readers (MacBook Air/Pro, Magic Keyboard with Touch ID). Prompts with native Touch ID before removing system `LaunchDaemons`, uninstalling privileged helper tools, or deleting protected APFS snapshots.
   - **System `sudo` Touch ID Integration:** Inspects `/etc/pam.d/sudo_local` and provides 1-click configuration to enable Touch ID across terminal and command-line `sudo` tools via Apple's official `pam_tid.so` PAM module.
   - Lists all **macOS Login Items** and **Background `LaunchAgents` / `LaunchDaemons`** with 1-click **"Remove Login Item"** and **"Unload & Trash"** controls so apps can't sneakily persist in the background.
10. **Screen & Keyboard Cleaner Mode**
    - Blanks all connected displays to pure black for a 2-minute countdown (or 1–5 min) and locks out accidental keyboard/trackpad presses so you can safely wipe your screen and keyboard with a cloth; press **`⌘ + Esc`** at any time to exit early.
11. **Weekly Scheduled Background Scan & Built-In Help Guide**
    - Uses a standard macOS `LaunchAgent` (`--background-scan`) that consumes **0 MB RAM** during the week, runs at your chosen day/hour, and displays native macOS Notifications when the weekly check starts and finishes.
    - Includes a built-in **MacCare Module Guide (`⌘?`)** and direct GitHub repository/issue links under the macOS **Help** menu.

---

## Requirements

- **macOS 14.0 (Sonoma) or newer** (Apple Silicon M1/M2/M3/M4)
- **Xcode Command Line Tools** (`xcode-select --install`)
- *(Optional, for Malware Scanner & Brew Updater)* **Homebrew** + **YARA**:
  ```zsh
  brew install yara
  ```

---

## Install (DMG Installer or Build from Source)

### Option A — Quick Install via `.dmg` (No Compiler Required)
1. Download **`MacCare-v2.6.1.dmg`** from the [**Latest GitHub Release**](https://github.com/ChipGillespie/MacCare/releases/latest).
2. Double-click `MacCare-v2.6.1.dmg` and drag **`MacCare.app`** into **`Applications`**.
3. On first launch on a new Mac, run `xattr -cr /Applications/MacCare.app` (or right-click `MacCare.app` → **Open**) so macOS Gatekeeper allows the bundle.

### Option B — Build from Source in 10 Seconds
Clone the repository and run `./build_app.sh` (or `./make_dmg.sh` to create a `.dmg` installer):

```zsh
git clone https://github.com/ChipGillespie/MacCare.git
cd MacCare
/bin/zsh build_app.sh

# Install into /Applications and launch:
ditto build/MacCare.app /Applications/MacCare.app
open /Applications/MacCare.app
```

---

## Project Structure

```text
MacCare/
├── Info.plist
├── build_app.sh                      # Compiles & signs the SwiftUI .app bundle (Apple Development or ad-hoc)
├── make_dmg.sh                       # Packages MacCare.app + /Applications shortcut into a .dmg installer
├── make_icon.swift                   # CoreGraphics squircle icon generator
├── docs/screenshots/                 # Native SwiftUI GUI screenshots
├── Tests/
│   ├── LsofParserTests.swift         # Standalone tests for the lsof parser (canned TCP/UDP rows)
│   ├── TouchIDManagerTests.swift     # Standalone tests for Touch ID diagnostics & PAM config parsing
│   ├── CoreLogicTests.swift          # Standalone tests for uninstaller, YARA, Sparkle, telemetry & JSON
│   └── run_tests.sh                  # Compiles and runs the tests: bash Tests/run_tests.sh
└── Sources/
    ├── MacCareApp.swift              # App entry point, Help menu + --background-scan CLI handler
    ├── Models.swift                  # Data models for system metrics, cleanup, uninstaller & updates
    ├── TouchIDManager.swift          # LocalAuthentication Touch ID biometrics & PAM sudo integration
    ├── SystemScanner.swift           # Hardware, Battery, Purgeable/Snapshots, AI Clutter, Caches & Schedule
    ├── SpaceLensScanner.swift        # Interactive directory storage visualizer & drill-down analyzer
    ├── AppUninstaller.swift          # Deep associated-file & Login Item scanner + clean uninstaller
    ├── FileHunter.swift              # Large files & two-pass SHA-256 duplicate finder
    ├── AppUpdater.swift              # Homebrew Cask/Formula & Sparkle feed updater
    ├── MalwareScanner.swift          # YARA + Apple XProtect.yara + Community Threat Feed scanner
    ├── NetworkPrivacyMonitor.swift   # Active connections, listening ports, Firewall & TCC/Privacy audit
    ├── LsofParser.swift              # Testable lsof -i parser + TCP/UDP listener/established classification
    ├── ScreenCleanerManager.swift    # Full-screen pure-black display & keyboard cleaning mode (⌘ + Esc)
    └── ContentView.swift             # Native macOS SwiftUI NavigationSplitView interface
```

---

## License

MIT License — free to use, modify, and share.
