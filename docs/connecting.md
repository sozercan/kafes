# Connect to a PC

[Set up Windows and connect](../README.md#get-started) once first. This page covers what
comes after that. To reach a PC that is not on your network, see
[Connect through Tailcat](tailcat.md).

## Saved PCs

After the first connection, Kafes lists the PC beside the form. Click its arrow, or
double-click it, to connect with the password or Microsoft sign-in in your Keychain.
The Start menu and the menu of the Kafes Dock icon list the same PCs while you're
disconnected. Control-click a PC and choose **Remove…** to forget it and its saved
password or sign-in. **New PC** clears the form without removing any saved PCs.

With five or more saved PCs, type part of the PC name, user name or domain in **Find PC or user**.
Press Return with one match to fill the form, or Escape to clear the filter. To reuse an address
or a domain-qualified user name elsewhere, Control-click the row and choose **Copy PC Address**
or **Copy User Name**.

## Windows domains

If you use a Windows domain, expand **Options** to enter it. A saved domain
stays visible the next time you connect.

## Clipboard

Under **Options**, **Clipboard** starts at **Text only** for each PC. **Text,
images and files** lets either computer request those items from the other
clipboard. Choose **Off** to keep both clipboards private. Kafes remembers
the setting for that PC, including its port.

You can paste a password copied from a password manager into Windows. If the Mac app marks it as
confidential, Kafes asks Windows to keep it out of its clipboard history and cloud clipboard.

## Settings

Choose **Kafes → Settings…** for the options that apply to every PC: Dock icons, displays,
tray icons, notifications, keyboard shortcuts, audio and video. They apply the next time you
connect. All start enabled except the
[notifications of all Windows apps](using-windows-apps.md#notifications-of-all-windows-apps),
which run a program on the PC. If video looks wrong, turn off **Show H.264 video with the GPU** and
reconnect, then **Hardware H.264 decoding**.

## Share devices with Windows

Enter the PC name, then open **Sharing** before connecting. All options
start off. A shared device is available to Windows apps throughout the session.
Disconnect and change the settings before starting a new session.

- **Microphone and camera.** Kafes remembers these switches for each PC and
  port, separately for Direct and Tailcat. Enter the Tailcat address before
  choosing devices. A new address starts with sharing off, and Kafes saves
  the choices for a new Entra pairing only after Windows connects.
  Allow access when macOS asks. You can change the permissions in
  **System Settings → Privacy & Security**. You can share the microphone with
  playback off. If Windows doesn't list a recording device, try reconnecting
  with playback enabled. Kafes removes the
  sound that the Mac plays from the microphone, so that calls work without
  headphones. macOS turns other apps down while Windows records. To record the
  microphone as it is, turn off **Remove echo from the microphone** in Settings.
  The camera uses the
  Mac's default device, sends up to 1080p if the camera and the Windows app
  support it, and requires hardware H.264 encoding.
- **Mac screen as a camera** (macOS 14 and later). Windows apps get another
  camera, **Mac Screen**, that shows a window or screen of your Mac. See
  [Share your Mac screen in a call](using-windows-apps.md#share-your-mac-screen-in-a-call).
- **Folder.** Click **Choose…** and pick one folder. In Windows File Explorer,
  open `\\tsclient\Mac`. Windows apps can read, change and delete files there.
- **Printer.** Set a default printer on the Mac. Windows needs the **Microsoft
  Print to PDF** driver installed to render jobs for the redirected printer.
  In the Windows print dialog, select **Mac Printer**. Kafes sends the PDF
  to the Mac's default queue and alerts you if submission fails. Check Print
  Center for the status of jobs the Mac accepted.

Folder and printer sharing stay active across automatic reconnects and switches
between apps and the desktop. After disconnecting, choose them again at sign-in.
If a device is missing, check that Windows allows redirection for that device
and that the remote app has microphone or camera access in Windows privacy settings.

## Lost connections

If the connection drops, such as when your Mac sleeps or changes networks, your Windows
apps stay on screen, dimmed, and take no input while Kafes reconnects. While your Mac is offline,
Kafes waits for a network. It gives up after five attempts, which takes at least a minute
unless your network keeps changing.

## Passwords and certificates

Kafes sends your credentials to the Windows host over an encrypted connection (Network Level
Authentication) instead of typing them into a remote login screen. Saving your password in your
Mac's Keychain is optional and enabled by default. To keep a PC in the list but remove the
saved password, select the account, turn off **Save password in Keychain** and connect.

For password sign-in, Kafes remembers the first certificate the PC presents (Windows
signs its own). If a later connection presents a different one, Kafes stops **before
sending your password**, shows both fingerprints and asks whether to trust the new one.
Reinstalling Windows changes the certificate; so would someone intercepting the
connection. A certificate issued for the PC's name by an authority your Mac trusts is
always accepted.
