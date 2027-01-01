# Kafes Helper on the PC

Remote Desktop shows Windows apps, but it does not say which ones are installed, and it forwards no
notifications. `KafesHelper.exe` does that on the PC. It is optional. With it, Kafes can:

- list the apps of the PC with their icons, in [**All Apps**](using-windows-apps.md#start-menu),
- take [files that you drop into a window](using-windows-apps.md#drop-files-into-a-window),
- find your other Windows sessions, and sign out of them when you say so,
- show the [notifications of all Windows apps](using-windows-apps.md#notifications-of-all-windows-apps).

Without it, all else works. Kafes puts no program on the PC and runs no scripts there.

## Install it

If you set up the PC with [KafesHelperSetup.exe](tailcat.md#set-up-the-pc), it is there already. Open
a newer download to update it.

On any other PC:

1. Download **KafesHelper.exe** from the
   [latest release](https://github.com/sozercan/kafes/releases/latest).
2. As an administrator, create the folder `C:\Program Files\Kafes Helper` and put the file in it. Kafes
   starts it only from there, where only administrators can change it. Windows has to be on drive C.
3. Connect again.

To remove it, delete that folder.

**On a work PC, ask first.** The program has no Windows code signature, and security software may
block or report it. The release page lists its SHA-256, and the
[source](../crates/kafes-helper) is in this repository.

## What it does

Kafes starts it with one command when you open a Windows app, drop files or sign out of a session. It
runs as you, without administrator rights and without a window, and ends after its answer. For
notifications, it runs until the connection ends. It writes its answers to the folder that Kafes shares
for opened files, so **Open Mac files in Windows apps** has to be on in Settings, and the PC has to
allow drive redirection. It connects to nothing else.

Earlier versions of Kafes used PowerShell for this, and copied `KafesHelper.exe` to
`%LOCALAPPDATA%\Kafes` for notifications. Kafes no longer uses that folder.
