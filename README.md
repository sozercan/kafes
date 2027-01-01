<div align="center">

# Kafes

**Windows apps, as native Mac windows.**

Kafes connects to a Windows PC or VM you already have and shows each of its apps
as a real window on your Mac, with its own Dock icon, place in ⌘-Tab and menu bar.

[![macOS 13+](https://img.shields.io/badge/macOS-13%2B-000000?style=flat-square&logo=apple&logoColor=white)](#requirements)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-555555?style=flat-square)](#requirements)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue?style=flat-square)](LICENSE)

<img src="docs/images/desktop.png" width="880" alt="File Explorer, Paint and Notepad from a Windows PC as windows on a Mac desktop, each with its own Dock icon">

</div>

## What you get

- **A Dock icon for each Windows app.** Notepad, Excel or anything else gets its own icon,
  app menu and place in ⌘-Tab. Its windows move, resize, minimize and go full screen like
  any other.
- **Your Mac shortcuts.** ⌘C, ⌘V and ⌘S work in Windows apps, and ⌘← or ⌥⌫ edit text the
  way they do on a Mac.
- **Your Mac files.** Drop a document on an app's Dock icon or use Open With in Finder. What
  Windows saves goes back to the original. Drop files on a window to attach or paste them there.
- **Your trackpad.** Pinch to zoom, and swipe to go back and forward.
- **Copy, paste and sound.** Text moves between the Mac and Windows, and Windows audio plays
  on your Mac. Images, files, your microphone, camera, a folder and a printer are up to you.
- **Your Mac screen in Teams calls.** Show a window or screen of your Mac to a call on the PC.
- **Awake for video and calls.** While a Windows app keeps its display on, your Mac's stays on.
- **Tray icons in the menu bar.** Their balloons arrive as Mac notifications.
- **Notifications from every Windows app.** New chats and mail show up on your Mac.
  [Optional](docs/using-windows-apps.md#notifications-of-all-windows-apps), as it runs a small
  helper on the PC.
- **Spotlight and Shortcuts.** Open a Windows app or connect to a PC from either.
- **All your displays.** Put Windows apps on any of them.
- **The whole desktop too.** Switch to it from the menu bar whenever you want it.

## Requirements

- **Mac:** Apple Silicon with macOS 13 Ventura or later.
- **Windows:** a PC or VM with Windows 10 or 11 **Pro, Enterprise or Education**. Windows
  Home cannot accept Remote Desktop connections.

## Get started

### 1. Install Kafes

With [Homebrew](https://brew.sh):

```sh
brew install --cask sozercan/repo/kafes
```

Or download the DMG from the [latest release](https://github.com/sozercan/kafes/releases/latest)
and drag Kafes to Applications. Kafes is not notarized, so macOS blocks a downloaded copy the
first time you open it. Allow it in **System Settings → Privacy & Security** with
**Open Anyway**. The Homebrew install removes that block for you.

You can also [build Kafes from source](docs/building.md).

### 2. Set up Windows

Do this once on the PC. To reach it from anywhere, install
[Kafes Helper](docs/tailcat.md) and skip the rest of this step. For a PC on your own network,
copy [`windows/setup.ps1`](windows/setup.ps1) to it and run it in an administrator PowerShell:

```powershell
powershell -ExecutionPolicy Bypass -File setup.ps1
```

It turns on Remote Desktop and lets Remote Desktop clients start single programs. It
installs nothing, and `setup.ps1 -Undo` removes the RemoteApp settings again. If you
prefer to import them by hand, [`windows/enable-remoteapp.reg`](windows/enable-remoteapp.reg)
holds the same two settings.

To see all apps of the PC, its notifications and more on your Mac, also install the optional
[Kafes Helper](docs/helper.md) there.

Then **sign out of the PC**. While you are signed in at its own screen, Windows 11 may not
open apps on your Mac, and Windows sends no notifications to it.

### 3. Connect

For **Direct**, enter the PC name printed after `Ready:` by `setup.ps1`, or its IP address.
Use your Windows account password, not your Windows Hello PIN. For a name like `CORP\alex`,
enter `alex` in **User name** and `CORP` in **Options → Domain**. Click **Connect**.

For **Kafes Helper**, paste its full pairing code into **PC** and follow the
[pairing steps](docs/tailcat.md#set-up-the-pc).

<p align="center">
  <img src="docs/images/connect.png" width="600" alt="The Kafes connection window, with saved PCs beside the form for a PC, user name and password">
</p>

Kafes keeps your password in your Mac's Keychain unless you turn that off, and lists the PC
beside the form for next time.

### 4. Open an app

Click the four-pane **Windows Start** icon in the Mac menu bar and pick an app, or choose
**All Apps** to find any app installed on the PC.

<p align="center">
  <img src="docs/images/start-menu.png" width="600" alt="The Start menu in the Mac menu bar, connected to a PC and listing File Explorer, Calculator, Notepad and Paint">
</p>

Kafes adds the apps you open to Spotlight, so next time you can start them from there or
keep them in the Dock.

## Learn more

- [Troubleshooting](docs/troubleshooting.md): find a fix by symptom, from the first sign-in
  to missing apps, files and devices.
- [Use Windows apps on your Mac](docs/using-windows-apps.md): the Start menu, keyboard
  shortcuts, Dock icons, Mac files, trackpad gestures, tray icons, Shortcuts and
  [limitations](docs/using-windows-apps.md#limitations).
- [Connect to a PC](docs/connecting.md): saved PCs, the clipboard, sharing your microphone,
  camera, a folder or a printer, and how Kafes protects your password.
- [Connect through Tailcat](docs/tailcat.md): reach a PC without opening its Remote Desktop
  port to the internet.
- [Microsoft Entra sign-in](docs/entra.md): use a work account.
- [Build Kafes](docs/building.md): versions, options and signing.
- [Kafes on iPad and iPhone Duo](docs/ios.md): a prototype to build yourself.

Found something broken? [Open an issue](https://github.com/sozercan/kafes/issues).

## License

[MIT](LICENSE)
