# Kafes

Kafes shows the windows of Windows apps as native Mac windows, much like Parallels
Coherence. It does not run Windows itself: it connects over Remote Desktop (RDP RemoteApp)
to a Windows PC or VM you already have.

> A *kafes* is the wooden lattice screen on old Ottoman windows. You see through it from
> one world into another.

## Status

Early and experimental. The app builds and runs, and its tests pass against a mock
Windows host that is part of this repository. **It has not been run against real Windows
yet**, so expect rough edges there: see [Not verified yet](#not-verified-yet).

Covered by automated tests against the mock host:

- Connect, start a program, and get one borderless Mac window per Windows window, placed
  and drawn where the server put it.
- Windows follow the server when they move, resize and close.
- Key presses reach the server, as do mouse clicks, drags and typed Unicode text in the core.
- Resizing from the Mac side: the server applies the size it accepts.
- Popups such as menus are recognized, and a second program starts in the same session.

Written but not exercised by a test or by hand yet:

- Mouse and scroll wheel input from real Mac events, and ⌘ sent as Ctrl.
- Dragging a Mac window edge to resize, minimizing to the Dock, and window order and focus
  following the server.
- Text clipboard sharing, pointer shapes, and typing through a Mac input method.

## Requirements

- An Apple Silicon Mac with macOS 13 or later.
- To build: Xcode with Swift 5.10 or later, and Rust through `rustup`, which installs the pinned toolchain.
- A PC or VM with Windows 10 or 11 **Pro, Enterprise or Education**. Windows Home cannot
  accept Remote Desktop connections.

## Build

```sh
scripts/build.sh        # builds build/Kafes.app
open build/Kafes.app
```

## Prepare Windows

Copy [`windows/setup.ps1`](windows/setup.ps1) to the PC and run it once in an
administrator PowerShell:

```powershell
powershell -ExecutionPolicy Bypass -File setup.ps1
```

It turns on Remote Desktop and lets Remote Desktop clients start single programs. It
installs nothing, and `setup.ps1 -Undo` removes the RemoteApp settings again.
[`windows/enable-remoteapp.reg`](windows/enable-remoteapp.reg) holds the same two RemoteApp
settings for people who prefer to import them by hand.

Then sign out of the PC. Windows 11 Pro allows one session per user: if you are signed in
at the PC's own screen, or connected from another Remote Desktop app, connecting from
Kafes takes that session over.

## Connect

Open Kafes and enter the PC's name or address, your Windows user name and password, and
the program to start, such as `notepad.exe` or a full path. Kafes signs in with Network
Level Authentication only, so the password is never typed into a remote login screen.

| Shortcut | What it does |
| --- | --- |
| ⌘ + key | Sent to Windows as Ctrl + key (can be turned off when connecting) |
| ⌘Q | Closes the Windows window in front, so its app can ask to save |
| ⌥⌘Q | Quits Kafes; the Windows apps keep running on the PC |
| ⌘M, ⌘H, ⌘` | Minimize, hide and switch windows, as in any Mac app |

## Try it without Windows

```sh
scripts/run-mock.sh
```

This starts the mock host, a fake PC that serves toy windows, and connects Kafes to it.
Drag a window by its title bar, click its body to recolor it, right-click for a popup,
type to draw squares, and click the red box to close it.

## Tests

```sh
cargo test                                  # core, and core against the mock host
cargo build --release -p kafes-mockhost
scripts/build.sh && swift test --package-path app   # the app against the mock host
```

The app test opens a real window for a moment.

## Not verified yet

These need a real Windows PC, which the tests do not have:

- Signing in with Network Level Authentication, and reconnecting after sleep.
- Windows' own graphics path, where each window can arrive as a separate surface.
- Cropping the invisible resize borders that Windows 10 and 11 put around windows.
- Real menus, tooltips, dialogs and multi-window apps such as Office.

Known gaps in this version:

- One display: the session desktop is the primary display at the size it had when you connected.
- No audio, file sharing, drag and drop or per-app Dock icons. See [docs/design.md](docs/design.md) for the plan.
- H.264 video is not decoded yet, so Windows falls back to its other codecs.
- The build is signed ad hoc, so macOS may ask again for Keychain access after each rebuild.

## How it is built

```
app/                    Swift/AppKit app: windows, input, connection window
crates/kafes-core/      Rust session core on IronRDP, behind a small C interface (include/kafes.h)
crates/kafes-mockhost/  A fake Windows host for development and tests
windows/                One-time setup for the Windows side
docs/                   Design and the research behind it
```

The part that parses data from the network is written in Rust on
[IronRDP](https://github.com/Devolutions/IronRDP), pinned to one commit. The Mac side is
plain AppKit. [docs/research.md](docs/research.md) covers the prior art and why this split.

## License

MIT. See [LICENSE](LICENSE).
