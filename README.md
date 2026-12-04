<div align="center">

# Kafes

**Windows apps, as native Mac windows.**

Kafes connects to a Windows PC or VM you already have and shows each of its apps
as a real window on your Mac, with its own Dock icon, place in ⌘-Tab and menu bar.

[![macOS 13+](https://img.shields.io/badge/macOS-13%2B-000000?style=flat-square&logo=apple&logoColor=white)](#requirements)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-555555?style=flat-square)](#requirements)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue?style=flat-square)](LICENSE)

</div>

---

> [!WARNING]
> Kafes is early and experimental. It has signed in to a Windows 11 Pro VM and shown
> Notepad as a Mac window, but most of it has not met real Windows apps yet. Expect rough
> edges, and see [Limitations](#limitations).

## How it works

Kafes does not run Windows. It talks to Windows over Remote Desktop (RDP RemoteApp), so
Windows draws only the app windows, not a desktop. Kafes turns each of those windows into
a borderless Mac window that moves, resizes, minimizes and closes like any other.

- **One Dock icon per Windows app.** Notepad, Excel or anything else gets its own icon,
  app menu and place in ⌘-Tab.
- **Mac shortcuts carry over.** ⌘C, ⌘V, ⌘S and the rest arrive in Windows as Ctrl.
- **Shared text clipboard.** Copy on one side, paste on the other.
- **Your password stays local.** Kafes signs in with Network Level Authentication, so you
  never type into a remote login screen, and the password is kept in your Keychain.

## Requirements

|  |  |
| --- | --- |
| **Mac** | Apple Silicon, macOS 13 Ventura or later |
| **Windows** | Windows 10 or 11 **Pro, Enterprise or Education** on a PC or VM. Windows Home cannot accept Remote Desktop connections. |
| **To build** | Xcode with Swift 5.10 or later, and Rust through [`rustup`](https://rustup.rs) |

## Install

There is no prebuilt download yet. Build the app from source:

```sh
git clone https://github.com/sozercan/kafes.git
cd kafes
scripts/build.sh
open build/Kafes.app
```

`rustup` installs the pinned Rust toolchain on the first build. Move `build/Kafes.app` to
`/Applications` if you like.

## Set up Windows

Do this once on the PC. Copy [`windows/setup.ps1`](windows/setup.ps1) to it and run it in
an administrator PowerShell:

```powershell
powershell -ExecutionPolicy Bypass -File setup.ps1
```

It turns on Remote Desktop and lets Remote Desktop clients start single programs. It
installs nothing, and `setup.ps1 -Undo` removes the RemoteApp settings again. If you
prefer to import them by hand, [`windows/enable-remoteapp.reg`](windows/enable-remoteapp.reg)
holds the same two settings.

Then **sign out of the PC**. Windows allows one session per user, so connecting from
Kafes takes over a session you have open at the PC's own screen or in another Remote
Desktop app.

## Connect

Open Kafes and enter:

1. The PC's name or address.
2. Your Windows user name and password.
3. The program to start, such as `notepad.exe` or a full path.

The first time you connect, Kafes remembers the certificate the PC presents (Windows
signs its own). If a later connection presents a different one, Kafes stops **before
sending your password**, shows both fingerprints and asks whether to trust the new one.
Reinstalling Windows changes the certificate; so would someone intercepting the
connection. A certificate issued for the PC's name by an authority your Mac trusts is
always accepted.

## Keyboard shortcuts

| Shortcut | What it does |
| --- | --- |
| ⌘ + key | Sent to Windows as Ctrl + key. You can turn this off when connecting. |
| ⌘Q | Closes the Windows window in front, so its app can ask to save |
| ⌥⌘Q | Quits Kafes. The Windows apps keep running on the PC. |
| ⌘M · ⌘H · ⌘` | Minimize, hide and switch windows, as in any Mac app |

## Dock icons

While a Windows app has windows open, Kafes gives it a small Mac app of its own, named
after it and showing its icon. These live in
`~/Library/Application Support/Kafes/Apps/<PC>/`.

Quitting one of them (⌘Q, or Quit in the Dock) closes that app's windows on Windows, so it
can still ask to save. Windows that Windows does not attribute to an app stay with Kafes
itself.

To keep every window in Kafes instead:

```sh
defaults write dev.kafes.Kafes dockIconPerApp -bool false
```

## Limitations

- **One display.** The Windows session uses your main display at the size it had when
  you connected.
- **No audio, file sharing or drag and drop** yet.
- **Dock icons are not launchers yet.** Opening one while its Windows app is not running
  just opens Kafes.
- **Keychain prompts after rebuilding.** The app is signed ad hoc, so macOS may ask for
  Keychain access again after each build.
- **Untested on real Windows:** reconnecting after sleep, real menus, tooltips and
  dialogs, and multi-window apps such as Office.

Found something broken? [Open an issue](https://github.com/sozercan/kafes/issues). Want to
help? See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[MIT](LICENSE)
