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
- **Audio playback** and optional microphone input.
- **Device sharing** for the default camera, one selected folder and the default printer.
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

## Current implementation

The session uses IronRDP for RemoteApp, audio and the native Mac clipboard.
Text-only mode restricts offers and requests to Unicode text. File and image sharing
requires opting in for the selected host. Keyboard layout changes use RAIL when
negotiated. The text input channel supplies the location for Mac composition.

Playback starts from a 60 ms buffer. When audio arrives late enough to starve
the device, as it can through a relay or under graphics load, the target grows
to keep the burst that ends the stall, up to 400 ms. It returns toward 60 ms
while the buffer keeps unused headroom. The first eight seconds of a sound
never grow the target, because Windows starts a sound with bursts and pauses
of its own. A silence longer than 400 ms ends a sound, so the next one starts
that period again.
When a burst exceeds the limit, the player keeps the current target queued
after filling the current device callback and discards the rest. Windows also
changes codec during the first seconds of a sound. The player keeps its
device stream and buffered audio when the sample rate and channels stay the
same. Device buffering and network delay add to the target.
Microphone setup runs on a worker so a slow device open leaves the session
responsive. If both workers are still closing earlier devices, a new channel can
queue its negotiation until a worker is free. Windows chooses the packet size.
At most four microphone packets per channel wait for the session, and packets
expire after 60 ms in that queue.

The optional camera answers Windows sample requests with 720p H.264 at up to
30 fps. A camera that delivers another size is scaled to fit. Discovery, startup and teardown run separately from frame delivery.
AVFoundation discards late frames. VideoToolbox encodes only when a
request and a queue slot are available. A failed send forces a keyframe on the
next attempt. The folder and printer use the native RDPDR backend. Kafes never
shares the home folder automatically. The Mac printer requests PDF rendering
on Windows so CUPS can print on queues without PostScript support. Submission
can finish after disconnect, so its error callback holds no session state.

An ordered worker decodes and composites RemoteApp graphics so the session can
still send input, microphone packets and camera frames during a slow decode.
The session pauses reads at 32 outstanding graphics messages or 8 MiB of input,
whichever comes first. The last complete message can exceed that byte threshold.
Window changes wait for earlier paints. The worker can queue one completed batch.

VideoToolbox reuses YUV planes across frames. IronRDP converts rows of AVC420
and AVC444 pixels to RGBA, and Kafes converts changed regions to premultiplied
BGRA in place. Each AppKit process draws its own
IOSurface-backed bitmap with a Core Graphics fallback. The Dock socket still carries
pixel bytes. No cross-process shared surface is required.

The session and Dock reader each bound queued deliveries to 64 MiB, admitting larger
updates individually. An unresolved window holds its latest state and one accumulated
bitmap. A slow Dock app gets one batch of writes at a time. Kafes merges successive
paints of the same region. It retains each proxy window's complete bitmap so local
rendering can resume even if the server never repaints the window. Hidden windows
parked after a proxy exits share the 256 MiB recovery budget. Kafes can discard
their cached pixels to make room for a running app, retaining the window identity
for the next paint. If a running app still exceeds the budget or its write backlog
grows too large, Kafes takes over its windows and reuses their bitmaps.

## Architecture sketch (including planned features)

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
2. Measure VideoToolbox H.264 CPU use and end-to-end latency against Windows.
3. Check IME positioning, local move and resize, and transparent windows against Windows.
4. **Guest bootstrap:** app list and icons, keep-alive, our own channel round-trip.
5. Test Dock focus, ⌘-Tab, Spotlight launchers and Mission Control with real Windows application IDs.

## Open questions

1. **Hosts:** a local VM only, any RDP host (VM, LAN PC, Tailscale), or both? Proposal: any RDP host, with VM start/pause as an optional v2 add-on.
2. **Engine:** IronRDP first, falling back to FreeRDP? Proposal: yes, decided by spike 1.
3. **Guest agent in v1:** zero install, using PowerShell through `\\tsclient` the way pstsc does, or an installed service from the start? Proposal: zero install in v1, the agent in v2.
4. **⌘-Tab per app:** decided: one process per app. Each Dock app is a copy of the Dock executable from Kafes.app in a generated bundle, and draws its own windows from pixels Kafes forwards over a local socket.
5. **Start from kkguai/pstsc code (MIT) or write it clean** using them as reference? Proposal: write it clean and borrow techniques with attribution. Their code is built around FreeRDP and has no tests.
6. **License:** decided: MIT.
7. **Distribution:** whether to sign and notarize with a Developer ID. It matters for trust, since this app handles passwords.
