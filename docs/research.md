# Prior art research

Snapshot as of 2026-11-30. Star counts and dates drift, so re-check before relying on them.

## Summary

- **No mature open-source macOS RemoteApp client exists.** The only real ones are [pstsc](https://github.com/D-opamin-e/pstsc) and its fork [kkguai](https://github.com/kkguai666/kkguai), both under a month old with 0–1 stars. Neither manages a VM or handles file associations.
- **FreeRDP's own Mac client has no RemoteApp (RAIL) support.** RAIL landed in the SDL3 client (X11/Wayland) in Sep 2026 ([#13133](https://github.com/FreeRDP/FreeRDP/pull/13133)). Every working Mac client embeds libfreerdp and builds its own window layer.
- **IronRDP got a full RAIL stack on 2026-10-23.** It decodes window orders, handles the RAIL channel, draws each window from its own surface, and ships a winit `--remote-app` viewer. It is young and nothing ships it in production yet.
- **Parallels Coherence is the UX bar.** It gets there with in-guest drivers and services (Parallels Tools), not plain RDP.
- **Microsoft documents RemoteApp only for Remote Desktop Services (Windows Server).** On Windows 11 Pro it works through registry flags but is unsupported, and Windows updates have broken it before (KB5070311, Nov 2025).

## Commercial products

Columns: PD = Parallels Desktop Coherence, Unity = VMware Fusion Unity, VBox = VirtualBox seamless, WinApp = Microsoft Windows App RemoteApp on Mac, CX = CrossOver.

| Feature | PD | Unity | VBox | WinApp | CX |
|---|---|---|---|---|---|
| Dock icon per app, with menu | ✓ | ✓ (Intel only) | ✗ | partial | ✓ launchers |
| Start menu from Dock or menu bar | ✓ | ✓? | ✗ | ✗ | partial |
| Windows tray icons in the Mac menu bar | ✓ | ? | ✗ | ✗ (supported by the protocol) | ? |
| Launchpad, Spotlight and `.app` launchers | ✓ | partial | ✗ | ✗ | ✓ |
| Finder "Open With" a Windows app | ✓ | ✓ | ✗ | ✗ | ✓ |
| Clipboard | ✓ | ✓ | ✓ | ✓ (hangs on images) | native |
| File drag and drop | ✓ | ✓ | partial | ✗ | native |
| Link routing between macOS and Windows | ✓ | ? | ✗ | ✗ | partial |
| Mac-style shortcuts (⌘C→Ctrl+C) | ✓ profiles | ✓ | partial | partial (English layouts only) | ✓ |
| Spaces and Mission Control | partial | partial | ✗ | partial | ✓ |
| Retina | ✓ | ✓ | partial | ✓ | ✓ |
| Works on Apple Silicon | ✓ | ✗ (removed in 13.6) | partial | n/a (remote) | Rosetta |

How Coherence works: Parallels Tools installs a Coherence service (`prl_cc.exe`), a WDDM display driver, and hook DLLs. It runs against the real console session, so the Start menu, tray, and Action Center all exist.
- Window shadows and halos are still buggy even for Parallels ([forum](https://forum.parallels.com/threads/white-border-around-windows-and-white-background.368040/)).
- Drag and drop, file associations, and link routing all go through its private Tools channel. Plain RDP has no equivalent.

### UX worth copying

1. One Dock icon per Windows app, with New, Quit, and Show All Windows.
2. The Start menu one click away, from a menu bar item or Dock icon.
3. Windows tray icons as Mac menu bar items. RAIL already sends notification icons.
4. A real `.app` per Windows app, so it shows up in Spotlight and Launchpad and can be pinned to the Dock.
5. Finder "Open With" for Windows apps, with an opt-in prompt before making one the default.
6. A per-link-type choice of which side handles links.
7. Per-app keyboard profiles and layout-aware shortcut mapping, not hard-coded QWERTY.
8. Windows toast notifications shown as macOS notifications, plus Do Not Disturb sync.
9. A one-key switch between seamless windows and a full desktop window, as the escape hatch when seamless breaks.
10. CrossOver-style "bottles": group launchers and settings by backend, whether a VM or a remote PC.

### Pain points to beat

1. Context menus and popups that disappear or open behind the main window ([Windows App](https://techcommunity.microsoft.com/idea/azurevirtualdesktop/remoteapp-macos-rd-client-not-rendering-context-menus-works-on-windows-rd-client/3905210), [Parallels KB131168](https://kb.parallels.com/en/131168)).
2. Z-order and focus fights between Mac and Windows windows, such as dialogs vanishing when focus moves ([Windows App release notes](https://learn.microsoft.com/windows-app/whats-new)).
3. Clipboard hangs, especially with images ([Windows App](https://techcommunity.microsoft.com/idea/azurevirtualdesktop/windows-app-hangs-when-images-are-copied-to-local-machines-clipboard/4259428), [winboat#371](https://github.com/winboat-org/winboat/issues/371)).
4. Shadow halos and white borders on menus ([Parallels forum](https://forum.parallels.com/threads/context-menue-shadows-on-win11-vm.368705/)).
5. Windows updates silently breaking seamless mode.
6. Mission Control showing wrong or duplicated windows ([Parallels forum](https://forum.parallels.com/threads/coherence-mission-control-and-duplicated-inaccurate-windows.355298)).
7. Multiple monitors: blank windows, mouse offsets, and maximize going wrong ([winapps#614](https://github.com/winapps-org/winapps/issues/614), [winboat#289](https://github.com/winboat-org/winboat/issues/289)).
8. Windows apps taking over file associations for Mac file types ([Parallels forum](https://forum.parallels.com/threads/file-association-hijacking-stop-it.349415/)).
9. Shortcut mapping that breaks on non-English layouts.
10. Integration features quietly breaking or being removed over time.

## Open-source projects

| Project | ★ / last push / license | How it works | Windows-side setup | App discovery | VM lifecycle |
|---|---|---|---|---|---|
| [winapps](https://github.com/winapps-org/winapps) | 16.2k / 2026-11 / AGPL-3.0 | One `xfreerdp /app` process per app (Linux) | dockur unattended install + `RDPApps.reg` | 92 hand-written app definitions + `ExtractPrograms.ps1` | Pauses the VM when idle; resyncs the clock after sleep |
| [WinBoat](https://github.com/winboat-org/winboat) | 23.5k / 2026-10 / MIT | Electron front end, FreeRDP per app | dockur + **Go guest agent** (`/apps`, `/get-icon`, `/rdp/status`, self-update) | Start Menu shortcuts (`.lnk`), App Paths, Store apps | Pauses and resumes the container |
| [Cassowary](https://github.com/casualsnek/cassowary) | 3.6k / stale 2024 / GPL-2.0 | xfreerdp `/app` + Python agent in Windows | Python server | App Paths | libvirt auto-suspend (broken) |
| [LinOffice](https://github.com/eylenburg/linoffice) | 1k / 2026-11 / AGPL-3.0 | Derived from WinApps; Office only | Unattended Office install, debloat | Fixed list | Auto-suspend, clock sync |
| [pstsc](https://github.com/D-opamin-e/pstsc) | 0 / 2026-10 / MIT | **Swift + libfreerdp behind a C shim of about 1.4k lines. One long-lived session, one NSWindow per RAIL window** | Two `.reg` files | `Get-StartApps` + `IShellItemImageFactory` icons, run by a hidden PowerShell started through `\\tsclient` | None |
| [kkguai](https://github.com/kkguai666/kkguai) | 1 / 2026-11 / MIT | Fork of pstsc: Retina, IME, text clipboard, connection watchdog, Tailscale discovery, updater | Same | Same | None |
| [RemoteApp Tool](https://github.com/kimmknight/remoteapptool) | 4.0k / 2024 / custom | Windows-side tool that publishes apps and generates `.rdp` files | Allow-list entries | Manual | – |
| [FreeRDP](https://github.com/FreeRDP/FreeRDP) | 14k / today / Apache-2.0 | MacFreeRDP: **no RAIL** | | | |
| [RDPKit](https://github.com/steelbrain/RDPKit) | Swift RDP library | Graphics pipeline + VideoToolbox H.264, **no RAIL** | | | |

### Patterns that recur

- **One FreeRDP process per app** (WinApps, WinBoat, LinOffice). Fast to build but fragile: competing sessions, and it inherits every FreeRDP command-line regression. **pstsc's approach is better:** one embedded session, with extra apps started through RAIL Execute (`explorer.exe shell:AppsFolder\<AUMID>`).
- **App discovery:** either PowerShell run inside the session that writes to `\\tsclient`, or a guest agent. The agent is sturdier: it can report health, serve icons on demand, and update itself.
- **File opens:** rewrite host paths into `\\tsclient\...` through drive redirection.
- **Pausing the VM when idle**, then resyncing the clock after the host wakes.

### Tricks that already work in pstsc/kkguai

- Force the graphics pipeline on. Windows 11 drops RemoteApp sessions right after logon without it. Show a window only once its graphics surface arrives, which also hides the taskbar and Progman.
- Keep a hidden 1×1 window (or helper process) alive so the session isn't logged off when the last app closes.
- Do window moves and resizes on the Mac side when the server asks for a local move/size, then report the final rectangle. Ignore server position echoes for about 1.5 s. Add a 6 px resize band, because Windows 11's resize borders are invisible.
- Retina: `DesktopScaleFactor = 100 × backingScale`, `DeviceScaleFactor = 100`.
- Dock icons: group windows into apps with RAIL's GetAppId request, then generate a small proxy `.app` per app under Application Support. It talks to the main process through `DistributedNotificationCenter`.
  - **Limit:** ⌘-Tab and Mission Control still show the main process, not the per-app proxies.
- IME: `NSTextInputClient`, with the finished text sent as Unicode key events and the remote keyboard layout kept at en-US.

### Failure modes seen in the field

- **Getting Windows up and RDP reachable:** [winapps#251](https://github.com/winapps-org/winapps/issues/251), [winboat#591](https://github.com/winboat-org/winboat/issues/591).
- **Session conflicts and logoffs:** [winboat#840](https://github.com/winboat-org/winboat/issues/840), [winapps#333](https://github.com/winapps-org/winapps/issues/333).
- **Black or frozen windows:** [winapps#953](https://github.com/winapps-org/winapps/issues/953), [winapps#130](https://github.com/winapps-org/winapps/issues/130) (UAC prompts).
- **HiDPI:** [winapps#825](https://github.com/winapps-org/winapps/issues/825), [winboat#341](https://github.com/winboat-org/winboat/issues/341).
- **Keyboard and IME:** [winapps#43](https://github.com/winapps-org/winapps/issues/43), [winboat#602](https://github.com/winboat-org/winboat/issues/602).
- **FreeRDP version churn:** [winboat#698](https://github.com/winboat-org/winboat/issues/698).

## Choosing the RDP engine: IronRDP vs FreeRDP

The original comparison below used IronRDP `9f99614` and FreeRDP `3.34.0` on 2026-11-30.
Kafes pins [the IronRDP fork at `c30707d`](https://github.com/sozercan/IronRDP/commit/c30707df145a64e7b3a7a09837ed9b5391575e42),
based on [upstream `077d4f2`](https://github.com/Devolutions/IronRDP/commit/077d4f24b10564745980740b3b1dea3cd67942df) with RemoteApp compositor
optimizations and a macOS clipboard fix. The fork waits for the clipboard channel to be ready
before offering files, then reads the current pasteboard so a newer copy takes precedence.
Kafes retains a complete window bitmap so eligible vertical scrolls can reuse
existing rows at the exact display scale. Freshly exposed regions still arrive as pixels.
Kafes supplies its own VideoToolbox decoder through IronRDP's H.264 interface.

| Need | IronRDP | FreeRDP 3 |
|---|---|---|
| RAIL window orders and channel | Done in master, new: typed decode (#2195) and client (#2196), merged 2026-10-23 | Mature |
| Drawing each window from its own surface | Done in master, new (#2197) | Mature |
| Example RemoteApp client | `ironrdp-viewer --remote-app` (winit) | SDL3 on X11/Wayland only; nothing for Mac |
| Graphics pipeline with AVC420/444 video | Yes, but **no VideoToolbox decoder**; OpenH264 has a patent problem | Mature, with a native VideoToolbox decoder (2026-10) |
| Clipboard with files on macOS | New: `cliprdr-native/src/macos.rs` | Protocol only, no Mac glue |
| Audio, drive redirection, monitors, scaling | Mostly working; drive redirection is new | Mature |
| Network login (NLA) | Pure Rust (sspi-rs), no OpenSSL | Needs OpenSSL bundled |
| Custom channel for a guest agent | `Config::with_dvc` | Yes |
| Security advisories | 0 published | Hundreds in 2026, including RAIL use-after-frees (GHSA list) |
| Bindings for other languages | No RemoteApp in the bindings; we'd write our own C interface | We'd write a C shim, like pstsc's |
| License | MIT/Apache-2.0 | Apache-2.0 |

## Windows 11 Pro constraints

- Enable RemoteApp with `TSAppAllowList\fDisabledAllowList=1` and `fAllowUnlistedRemotePrograms=1`. Set `fSingleSessionPerUser=1` so reconnects rejoin the existing session.
- **Only one interactive session.** A RemoteApp connection takes over the console session, so use a dedicated account or a headless VM.
- On 24H2/25H2, RemoteApp runs through `RdpShell.exe`. KB5070311 broke it in Nov 2025; the workaround was `WinLogon\ShellPrograms\RdpShell.exe\ShouldStartRailRPC=1` ([BleepingComputer](https://www.bleepingcomputer.com/news/microsoft/microsoft-recent-updates-break-azure-virtual-desktop-remoteapp-sessions/)).
- A guest agent can talk to the client over a custom dynamic virtual channel, opened with `WTSVirtualChannelOpenEx(..., WTS_CHANNEL_OPTION_DYNAMIC)`.
