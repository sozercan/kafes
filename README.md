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

> [!NOTE]
> Kafes is early. It works with everyday Windows apps, but expect the odd rough edge, and
> see [Limitations](#limitations).

## How it works

Kafes does not run Windows. It talks to Windows over Remote Desktop (RDP RemoteApp), so
Windows draws only the app windows, not a desktop. Kafes turns each of those windows into
a borderless Mac window that moves, resizes, minimizes and closes like any other.

- **One Dock icon per Windows app.** Notepad, Excel or anything else gets its own icon,
  app menu and place in ⌘-Tab.
- **Mac shortcuts carry over.** ⌘C, ⌘V, ⌘S and the rest arrive in Windows as Ctrl.
- **Clipboard controls.** Share text, opt into images and files, or turn sharing off.
- **Windows audio.** Play remote sound through your Mac, with optional microphone input.
- **Device sharing.** Choose whether to share your camera, a folder or the default Mac printer.
- **VideoToolbox.** Decode H.264 on supported Macs when Windows offers it.
- **Network Level Authentication.** Kafes sends your credentials to the Windows host
  over an encrypted connection instead of typing them into a remote login screen.
  Saving your password in your Mac's Keychain is optional and enabled by default.

## Requirements

- **Mac:** Apple Silicon with macOS 13 Ventura or later.
- **Windows:** a PC or VM with Windows 10 or 11 **Pro, Enterprise or Education**. Windows
  Home cannot accept Remote Desktop connections.
- **To build:** Xcode with Swift 5.10 or later, and Rust through [`rustup`](https://rustup.rs).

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

Enter your PC's name or address and your Windows user name and password.
If you use a Windows domain, expand **Options** to enter it. A saved domain
stays visible the next time you connect.

Click **Connect**, then choose an app from [Start](#start-menu) in the Mac
menu bar. Kafes waits for your choice before starting a program.

Under **Options**, **Clipboard** starts at **Text only** for each PC. **Text,
images and files** lets either computer request those items from the other
clipboard. Choose **Off** to keep both clipboards private. Kafes remembers
the setting for that PC, including its port.

Windows audio playback and hardware H.264 decoding start enabled. If video looks
wrong, turn off **Hardware H.264 decoding** in **Options** and reconnect.

The first time you connect, Kafes remembers the certificate the PC presents (Windows
signs its own). If a later connection presents a different one, Kafes stops **before
sending your password**, shows both fingerprints and asks whether to trust the new one.
Reinstalling Windows changes the certificate; so would someone intercepting the
connection. A certificate issued for the PC's name by an authority your Mac trusts is
always accepted.

## Share devices with Windows

Enter the PC name, then open **Sharing** before connecting. All four options
start off. A shared device is available to Windows apps throughout the session.
Disconnect and change the settings before starting a new session.

- **Microphone and camera.** Kafes remembers these switches for each PC and
  port. Allow access when macOS asks. You can change the permissions in
  **System Settings → Privacy & Security**. You can share the microphone with
  playback off. If Windows doesn't list a recording device, try reconnecting
  with playback enabled. Use headphones to avoid echo. The camera uses the
  Mac's default device and requires 720p capture and hardware H.264 encoding.
- **Folder.** Click **Choose…** and pick one folder. In Windows File Explorer,
  open `\\tsclient\Mac`. Windows apps can read, change and delete files there.
- **Printer.** Set a default printer on the Mac. Windows needs the **Microsoft
  Print to PDF** driver installed to render jobs for the redirected printer.
  In the Windows print dialog, select **Mac Printer**. Kafes sends the PDF
  to the Mac's default queue and alerts you if submission fails. Check Print
  Center for the status of jobs the Mac accepted.

Folder and printer sharing apply only to this connection, including automatic
reconnects. Choose them again the next time you sign in. If a device is missing,
check that Windows allows redirection for that device and that the remote app
has microphone or camera access in Windows privacy settings.

## Start menu

Click the four-pane **Windows Start** icon in the Mac menu bar, even when another
app is in front. Choose **Connect to Windows…** to bring back the connection window.

Once connected, start File Explorer, Calculator, Notepad or Paint directly. The
menu also lists [saved launchers](#dock-icons-and-spotlight) for this PC and
Windows account. Choose **All Apps…** to browse installed apps in a Windows
File Explorer window, or **Run Program…** to enter a program name or path.
These apps open in the same session.

Choose **Customize Start Menu…** to add a Windows program by name or full path.
Use the switches to show or hide apps and the arrows to move them, then click
**Save**. Kafes remembers the list separately for each PC and Windows account.
Hiding an app leaves its Dock and Spotlight launchers alone. **Restore Defaults**
brings back the four built-in shortcuts and all saved launchers.

## Keyboard shortcuts

| Shortcut | What it does |
| --- | --- |
| ⌘ + key | Sent to Windows as Ctrl + key. You can turn this off when connecting. |
| ⌘Q | Closes the Windows window in front, so its app can ask to save |
| ⌥⌘Q | Quits Kafes. The Windows apps keep running on the PC. |
| ⌘M · ⌘H · ⌘` | Minimize, hide and switch windows, as in any Mac app |

Kafes asks Windows to use the corresponding keyboard layout for common Mac input
sources. Mac input methods compose locally. The candidate window follows the caret
when Windows reports it.

## Dock icons and Spotlight

With per-app Dock icons enabled, Kafes saves a launcher under
`~/Applications/Kafes/<PC>/` for each program you request that Windows confirms
it started. Find it in Spotlight or drag it to the Dock. When you are connected as
the same user on the same PC, opening the launcher starts the program. Otherwise,
Kafes fills in the connection window for confirmation or asks you to disconnect
from a different session first. The launcher contains no password.

Windows apps Kafes cannot match to a launcher get a separate Dock bundle under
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
- **No generic USB passthrough or file drag and drop.** Use a shared folder or the clipboard for files.
- **Server support varies.** Windows policies can disable clipboard transfer, audio or device sharing.
  Some Windows app IDs cannot be matched to a pinned launcher.
- **Permission prompts after rebuilding.** The app is signed ad hoc, so macOS may ask
  for Keychain, microphone or camera access again after each build.

Found something broken? [Open an issue](https://github.com/sozercan/kafes/issues). Want to
help? See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[MIT](LICENSE)
