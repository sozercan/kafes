# Kafes: design draft

Status: a first version exists and is tested against a mock host, not yet against real Windows; the [README](../README.md) says what works. This document is the plan beyond it. The evidence and links are in [research.md](research.md).

## What it is

Kafes is a macOS app that shows individual Windows apps as native Mac windows, much like Parallels Coherence. Instead of running the VM itself, it connects over RDP RemoteApp to a Windows machine you already have: a VM on your Mac (UTM, Parallels, VMware) or a PC on your network or Tailscale.

> A *kafes* is the wooden lattice screen on old Ottoman windows. You see through it from one world into another.

## Who it's for

People on Apple Silicon Macs who need a few Windows apps every day (Office, line-of-business tools, an engineering app) and want them to feel like Mac apps, not a remote desktop.

## Goals

1. **Each Windows window is a Mac window.** It moves, resizes, goes full screen, and works with Mission Control and Spaces like a native window.
2. **Each Windows app feels like a Mac app.** It gets its own Dock icon and menu, a launcher in Spotlight and Launchpad, and Quit closes it properly, so a "Save changes?" prompt still appears.
3. **Setup takes one step on Windows**: a script or `.reg` file, with nothing to keep maintaining.
4. **Reliable where others are flaky**: popups and menus, focus and z-order, clipboard, HiDPI, multiple monitors, IME, and surviving sleep and reconnect.
5. **Small and readable.** You should be able to audit it before giving it your Windows password.

## Non-goals (for now)

- **Creating or provisioning the Windows VM.** Apple's Virtualization.framework can't run Windows, so we leave that to UTM, Parallels or VMware and just connect.
- **GPU acceleration and gaming.** RDP can't provide that.
- **Intel Macs and Windows Home.** Windows Home can't accept RDP connections.
- **More than one Windows user at a time.** Windows 11 Pro allows only one interactive session.
- **A drop-in replacement for Parallels Tools.** Drag and drop and deep shell integration come later, if they come at all.

## Feature tiers

**v0: proof it works (spikes)**
- Connect to one host, start one app, and show its windows as borderless NSWindows. Move, resize, close, popups and menus all behave.
- Retina, typing including IME, and reconnect after sleep.

**v1: daily driver**
- **Session:** one long-lived session; more apps launch inside it. Hosts are saved, with the password in the Keychain, and reconnect is automatic.
- **Start menu:** a Start menu drawn by Kafes, in the menu bar and the Dock, listing installed apps with their icons.
- **Per app:** its own Dock icon and menu, and a `.app` launcher in `~/Applications/Kafes/<host>/`.
- **Clipboard:** text and images.
- **Audio out.**
- **Your Mac's home folder** available as a drive inside Windows.
- **Displays:** multiple monitors with Retina, and full-screen and Spaces support.
- **Shortcuts:** ⌘ mapped to Ctrl, layout-aware.
- **Recovery:** a "show full desktop" switch for when seamless mode breaks, and a diagnostics bundle plus a `diagnose.ps1` script for the Windows side.

**v2: real integration (needs a guest agent)**
- **Finder "Open With"** a Windows app, using generated document types and a path rewritten into `\\tsclient`.
- **Windows tray icons** as Mac menu bar items.
- **Windows notifications** shown as macOS notifications.
- **Link routing** in both directions between macOS and Windows.
- **VM lifecycle:** start or resume the VM when an app launches, pause it when idle, and resync its clock after the Mac wakes. This works through UTM, `prlctl` or `vmrun`.
- **File drag and drop**, the hardest item, using an agent that performs the OLE drop inside Windows.

## Architecture sketch

```
┌──────────────── macOS ─────────────────────────────────────┐
│ Kafes.app (Swift/AppKit)                                   │
│   WindowManager: one NSWindow per RAIL window,             │
│     with z-order, owner/child windows, popups, local       │
│     move/resize, Spaces and full screen                    │
│   InputBridge: keys → scancodes, NSTextInputClient for     │
│     IME, Unicode key events                                │
│   AppCatalog, Start menu, Dock proxies, launchers          │
│   Clipboard bridge, settings, Keychain                     │
│        │  narrow C interface (events in, events and        │
│        │  surfaces out)                                    │
│ kafes-core (Rust staticlib)                                │
│   Engine: IronRDP (pinned git rev), FreeRDP as fallback    │
│   Video decode: VideoToolbox H.264                         │
│   Our own channel ("kafes") for the guest agent            │
│                                                            │
│ Dock proxy .app per Windows app (tiny, generated)          │
└──────────────────────────┬─────────────────────────────────┘
                           │ RDP (TLS, NLA) + RAIL + graphics
┌──────────────────────────┴─ Windows 11 Pro ────────────────┐
│ RemoteApp enabled (.reg / setup script)                    │
│ kafes-agent (v1: PowerShell run through \\tsclient;        │
│              v2: service over our channel):                │
│   app list + icons, keep-alive, open file, tray,           │
│   notifications, drag-drop                                 │
└────────────────────────────────────────────────────────────┘
```

Why this split:
- The risky part is the RDP code that parses data from the network. Writing it in Rust (IronRDP) makes it memory-safe.
- AppKit work (subclasses, `NSTextInputClient`, delegates) is much easier in Swift than through Rust bindings.
- The C interface keeps the RDP engine swappable. FreeRDP 3.34 is the fallback if IronRDP's RemoteApp support turns out to be too immature.

## Biggest risks

1. **IronRDP's RemoteApp support is about 5 weeks old.** It may not hold up against Windows 11 25H2: menus, odd window shapes, reconnects.
2. **Microsoft doesn't support RemoteApp on Windows 11 Pro**, and Windows updates have broken it before (KB5070311).
3. **The cost of moving pixels:** video decoding, color conversion and copies to the Mac windows at 2× scale on a 5K display.
4. **⌘-Tab and Mission Control show "Kafes" instead of each app** unless every proxy draws its own windows (IOSurface + XPC). That decision is hard to change later.
5. **Drag and drop and file associations have no open-source precedent.**

## Spike plan (retire risks in this order)

1. **Test IronRDP's RemoteApp** with `ironrdp-viewer --remote-app` against Windows 11 25H2, using Notepad, Explorer, VS Code and Office: menus, tooltips, multiple windows, reconnect. **This decides IronRDP vs FreeRDP.**
2. **Video decoding:** a VideoToolbox H.264 decoder behind IronRDP's `H264Decoder` trait. Measure CPU and latency.
3. **C interface plus one Swift window:** surfaces drawn into a CALayer via IOSurface, `NSTextInputClient`, local move and resize.
4. **Guest bootstrap:** app list and icons, keep-alive, our own channel round-trip.
5. **Dock proxy:** confirm what ⌘-Tab and Mission Control look like with a proxy, and decide between a single process and one process per app.

## Open questions

1. **Hosts:** a local VM only, any RDP host (VM, LAN PC, Tailscale), or both? Proposal: any RDP host, with VM start/pause as an optional v2 add-on.
2. **Engine:** IronRDP first, falling back to FreeRDP? Proposal: yes, decided by spike 1.
3. **Guest agent in v1:** zero install, using PowerShell through `\\tsclient` the way pstsc does, or an installed service from the start? Proposal: zero install in v1, the agent in v2.
4. **⌘-Tab per app:** worth the complexity of one process per app (the proxy draws its own windows)? Proposal: one process for v1, but design the surface handoff (IOSurface) so it can move later.
5. **Start from kkguai/pstsc code (MIT) or write it clean** using them as reference? Proposal: write it clean and borrow techniques with attribution. Their code is built around FreeRDP and has no tests.
6. **License:** MIT, or Apache-2.0 to match the engines? Proposal: MIT or Apache-2.0 dual license, like IronRDP.
7. **Distribution:** whether to sign and notarize with a Developer ID. It matters for trust, since this app handles passwords.
