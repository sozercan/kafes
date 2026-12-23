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

Kafes connects to your Windows PC over Remote Desktop. By default it uses RemoteApp
to show each Windows app in a borderless Mac window that moves, resizes, minimizes
and closes like any other. You can [switch to the entire Windows desktop](#start-menu)
from the Mac menu bar.

- **One Dock icon per Windows app.** Notepad, Excel or anything else gets its own icon,
  app menu and place in ⌘-Tab.
- **Mac shortcuts carry over.** ⌘C, ⌘V, ⌘S and the rest arrive in Windows as Ctrl, and
  ⌘← or ⌥⌫ edit text the way they do in Mac apps.
- **Full screen.** Give a Windows app a Space of its own with ⌃⌘F.
- **All your displays.** Windows apps can sit on any of them, and stay where macOS tiling
  or a window manager puts them.
- **Open Mac files in Windows apps.** Drop a document on an app's Dock icon or use Open With
  in Finder. What Windows saves goes back to the original.
- **Drop files into a window.** Attach a Mac file to a message or paste it into a folder by
  dropping it on the [Windows window](#drop-files-into-a-window).
- **Trackpad gestures.** Pinch to zoom, and swipe to go [back and forward](#trackpad-gestures).
- **Tray icons in the menu bar.** Click them as you would in Windows. Their balloons arrive
  as Mac notifications.
- **Shortcuts and Spotlight.** Connect to a PC or open a Windows app from either, or from
  a shortcut of your own.
- **Steady on bad networks.** Windows keep their last picture, dimmed, until the
  connection is back.
- **Clipboard controls.** Share text, opt into images and files, or turn sharing off.
- **Windows audio.** Play remote sound through your Mac, with optional microphone input.
- **Awake for video and calls.** While a Windows app keeps its display on, your Mac's stays on.
- **Device sharing.** Choose whether to share your camera, a folder or the default Mac printer.
- **Optional [Tailcat](#connect-through-tailcat).** Reach a PC without opening its
  Remote Desktop port to the internet.
- **VideoToolbox.** Decode H.264 on supported Macs when Windows offers it.
- **Network Level Authentication.** Kafes sends your credentials to the Windows host
  over an encrypted connection instead of typing them into a remote login screen.
  Saving your password in your Mac's Keychain is optional and enabled by default.

## Requirements

- **Mac:** Apple Silicon with macOS 13 Ventura or later.
- **Windows:** a PC or VM with Windows 10 or 11 **Pro, Enterprise or Education**. Windows
  Home cannot accept Remote Desktop connections.
- **To build:** Xcode with Swift 5.10 or later, and Rust through [`rustup`](https://rustup.rs).
- **For Tailcat** you also need macOS 14 or later, Swift 6 and Go 1.27.4 or later
  to build the bundled helper.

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

The build includes Tailcat automatically when the tools above are available.
Use `KAFES_TAILCAT=1 scripts/build.sh` to require it or `KAFES_TAILCAT=0 scripts/build.sh`
to build with direct connections only.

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

After the first connection, Kafes lists the PC beside the form. Click its arrow, or
double-click it, to connect with the password or Microsoft sign-in in your Keychain.
The Start menu and the menu of the Kafes Dock icon list the same PCs while you're
disconnected. Control-click a PC and choose **Remove…** to forget it and its saved
password or sign-in.

Under **Options**, **Clipboard** starts at **Text only** for each PC. **Text,
images and files** lets either computer request those items from the other
clipboard. Choose **Off** to keep both clipboards private. Kafes remembers
the setting for that PC, including its port.

Choose **Kafes → Settings…** for the options that apply to every PC: Dock icons, displays,
tray icons, keyboard shortcuts, audio and video. They all start enabled and apply the next time you
connect. If video looks wrong, turn off **Hardware H.264 decoding** and reconnect.

If the connection drops, such as when your Mac sleeps or changes networks, your Windows
apps stay on screen, dimmed, and take no input while Kafes reconnects. Kafes gives up
after five attempts, which takes at least a minute.

For password sign-in, Kafes remembers the first certificate the PC presents (Windows
signs its own). If a later connection presents a different one, Kafes stops **before
sending your password**, shows both fingerprints and asks whether to trust the new one.
Reinstalling Windows changes the certificate; so would someone intercepting the
connection. A certificate issued for the PC's name by an authority your Mac trusts is
always accepted.

### Connect through Tailcat

Set up RemoteApp as above. You can keep inbound RDP closed to the internet.
Kafes leaves existing firewall rules unchanged.

1. In Kafes, choose **Tailcat** and click **Copy Mac key**. This copies the
   Mac's public `nodekey:…` value.
2. On Windows, allow that key on the [Tailcat 0.6.0 server](https://github.com/tailscale/tailcat/tree/v0.6.0).
   For an existing server, keep its saved key and add the Mac to its allowlist.
   For a new server, replace `nodekey:…` below with the copied value and run
   these commands in PowerShell. `--fixed-region` pins the relay region so
   the saved address still works after a restart. Arrange for the second
   command to run at startup under the same account so the server is
   available before sign-in.

   ```powershell
   tailcat genkey --key=kafes --fixed-region
   tailcat serve --key=kafes --allow=nodekey:… 3389
   ```

3. In **PC**, enter the usual Windows name or IP address, including the port if
   it differs from 3389. Kafes uses this name for certificate checks and Windows
   sign-in. Paste the server's secret `tc…` address into **Tailcat**, enter your
   Windows credentials, and click **Connect**.

Kafes saves the Mac's private identity and each PC's Tailcat address in Keychain,
independently of **Save password in Keychain**. Leave **Tailcat** empty to reuse
a saved address or paste a new one to replace it. Launchers and reconnects use
the selected route. If the tunnel fails, Kafes stops. Choose **Direct** explicitly
to connect over ordinary RDP.

### Microsoft Entra sign-in through Tailcat

This experimental sign-in option requires
an Entra-joined Windows PC and a public client registration approved for the
[Microsoft RDP resource](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpbcgr/e967ebeb-9e9f-443e-857a-5208802943c2).
For a deployment you control, use your own Kafes registration and confirm tenant
policy with your administrator. Creating a registration alone does not grant RDP
access; never supply a client secret. The checked-in configuration is for
evaluation and uses a Microsoft-owned client, not a Kafes registration.

Kafes supports standalone system-browser sign-in, an explicit Safari flow and an
optional native Company Portal broker. The broker is separate from browser sign-in;
it requires a Mac configured for the
[Company Portal Enterprise SSO plug-in](https://learn.microsoft.com/en-us/entra/identity-platform/apple-sso-plugin)
and a signed build. Browser sign-in does not require paid Apple signing or MSAL.
The tenant controls which authentication methods are available. If it restricts
Enterprise SSO to specific apps, ask your administrator to allow the configured
bundle ID in the plug-in's
[`AppAllowList`](https://learn.microsoft.com/en-us/entra/identity-platform/apple-sso-plugin#enable-sso-for-specific-apps).

#### Safari passkeys without Apple signing

Set `KafesEntraBrowser` in [app/Info.plist](app/Info.plist) to select the flow:

| Mode | Callback and behavior |
| --- | --- |
| `safari-session` | Uses the standalone macOS [authentication session](https://developer.apple.com/documentation/authenticationservices/authenticating-a-user-through-a-web-service). The checked-in mode; it receives the configured custom callback automatically and does not use Company Portal or MSAL. |
| `safari` | Opens Safari explicitly and receives the callback automatically at `http://localhost:<ephemeral-port>/`. Kafes listens only on `127.0.0.1`. |
| `safari-native` | Opens Safari explicitly with Microsoft's native HTTPS callback. Copy the full callback URL and choose **Paste Safari URL** in Kafes. |
| `embedded` | Uses a temporary WebKit window and handles the callback internally. This is the legacy mode; it does not provide Microsoft's platform passkeys directly. |

For `safari-session`, register the exact custom redirect with the selected client
and set `KafesEntraRedirectURI` to that value. The checked-in standalone
evaluation configuration uses `msauth.com.microsoft.rdc.macos://auth`; this
callback is separate from Kafes's own bundle ID, `dev.kafes.Kafes`. For a
Kafes-owned broker registration, use the bundle-matching
`msauth.dev.kafes.Kafes://auth`. The broker and legacy embedded browser also
use `KafesEntraRedirectURI`. The embedded browser handles the callback internally
without registering the scheme with macOS.

For `safari`, register `http://localhost` (without a port or path) under
**Authentication → Add Redirect URI → Mobile and desktop applications**; see
[Microsoft's system-browser configuration](https://learn.microsoft.com/en-us/entra/identity-platform/scenario-desktop-app-configuration).
For `safari-native` and legacy `embedded` builds using the native HTTPS redirect, register
`https://login.microsoftonline.com/common/oauth2/nativeclient` under the same
platform. Embedded mode can also use the configured custom callback above.
Keep the native callback registered if older Kafes builds still use it. The native
callback page replaces its URL with `wrongplace` after about three seconds;
that is not an OAuth callback. The two automatic modes avoid that page. Kafes
reads the clipboard only when you click **Paste Safari URL** and verifies the
current sign-in's state. Do not share a callback URL; it may contain a
short-lived authorization code.

Kafes checks the PC over Tailcat before opening the browser; a Tailcat connection
error means the browser has not opened. A Tailcat timeout means the server did not
acknowledge this Mac; check that the server is running, the address is current
and the Mac key is allowed. Choose **Disconnect** in Kafes to cancel; closing
the browser alone does not cancel the pending request. Kafes never reads the
browser's cookies or passkeys.

All interactive browser modes request WebAuthn (`webauthn=1`). The system browser
can use Enterprise SSO when your organization allows it; otherwise Microsoft can
offer passkeys if your tenant enables them and you have registered one.
[Apple requires an associated domain for platform passkeys](https://developer.apple.com/documentation/authenticationservices/supporting-passkeys),
which the legacy WebKit window cannot provide. Standalone browser sign-in does
not share the native broker's token cache. If a saved account used a different
registration that lacks the chosen callback, verify it once in embedded mode
with its original callback before switching.

#### Optional Company Portal broker

Tailcat builds include Microsoft's authentication library (MSAL) by default
unless Safari mode is selected.
To use Company Portal, build Kafes yourself on a managed Mac with macOS 14 or
later and Enterprise SSO enabled for the work account and the system browser. You need:

- A Kafes-owned public client, approved for the
  [Remote Desktop resource](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpbcgr/e967ebeb-9e9f-443e-857a-5208802943c2),
  with a [callback matching the bundle ID](https://learn.microsoft.com/en-us/entra/msal/objc/redirect-uris-ios).
  The legacy core default is a Microsoft-owned Windows App client, which the broker rejects.
- A signing certificate and a macOS provisioning profile that covers the bundle ID and
  your team's `com.microsoft.identity.universalstorage` Keychain group.

In [app/Info.plist](app/Info.plist), set `KafesEntraClientID` and `KafesEntraRedirectURI`
to that registration, `KafesEntraBroker` to `true` and `KafesEntraBrowser` to `embedded`;
the checked-in `safari-session` mode excludes the broker. Then build:

```sh
export KAFES_SIGN_IDENTITY="YOUR_CERTIFICATE_FINGERPRINT"
export KAFES_PROVISIONING_PROFILE=/path/to/kafes.provisionprofile
KAFES_TAILCAT=1 scripts/build.sh
```

With `KafesEntraBroker` unset, a bundle-matching custom callback selects the broker
unless a browser mode is selected; set it to `false` to use that callback in the legacy
browser. An explicitly selected broker reports missing registration or signing settings
instead of falling back to WebKit. The native HTTPS callback is browser-only.

`scripts/build-entra-broker.sh` builds a separate app that checks the registration and
Company Portal sign-in without connecting to Windows. Quit Kafes before opening it.

When you need to sign in, MSAL requests WebAuthn through Company Portal.
If a browser is needed, MSAL opens the macOS system sign-in session, where
you can use a passkey when Microsoft and your organization offer one.

After Company Portal sign-in, macOS may open a system browser window to
authorize the Windows connection. This step requires browser SSO for the same
account. If Microsoft requires another sign-in or returns a different account,
Kafes stops. A successful broker check alone doesn't establish RDP access.

If an older Kafes version saved the account under a different client ID,
connect to Windows once with the current version built with the original
client ID and callback. This verifies the old account before you switch to
the broker build and approve the new registration for your saved launchers.

#### Sign in with a Tailcat address

1. Enable RemoteApp and [allow the Mac key on the Tailcat server](#connect-through-tailcat).
   Run Tailcat directly on the Windows PC or VM. Get its secret `tc…` address
   from that PC or a trusted administrator and transfer it privately.
2. Choose **Tailcat** and **Sign in with Microsoft Entra**. In **PC**, enter
   the Windows computer name, with a port if needed (for example, `DESK-42:3390`).
   Enter your primary work email in **User name**.
3. Paste the ordinary `tc…` address into **Tailcat** and click **Sign In**.
   Use the same work account in the Microsoft sign-in window. No PowerShell
   pairing script or certificate export is required.

After a successful connection, leave **Tailcat** empty to reuse the address
saved in Keychain. Kafes remembers the server's public key, tenant and device
IDs, and a hash of the Microsoft account identity. If Entra fails, Kafes
stops without trying a password or direct RDP.

**Keep me signed in** is on by default. Sign in once to grant offline access.
If Microsoft issues a [refresh token](https://learn.microsoft.com/en-us/entra/identity-platform/refresh-tokens),
Kafes saves it in the Mac login Keychain after Windows connects. On later
connections, even after you quit Kafes, it tries to get a new RDP access
token for the same account and PC without opening the browser. Your organization
can still require interactive sign-in. RDP access tokens and proof keys stay
in memory. Kafes never stores your Microsoft password or passkey.

To remove the saved sign-in, disconnect, select the PC and work account, and
click **Forget Sign-In**. This turns off **Keep me signed in** for that account
and PC. It leaves the Tailcat address, PC identity and Company Portal session
intact. You can also clear **Keep me signed in** before clicking **Sign In**
to connect without requesting an RDP renewal credential. In a broker build,
MSAL manages its own account cache. **Forget Sign-In** leaves that cache and
browser sessions intact. If Keychain denies removal, Kafes can still sign in
without saving a renewal credential; **Forget Sign-In** remains available to
retry cleanup. Allow Kafes access to the item in Keychain Access if prompted,
or unlock Keychain if it is locked. Browser and broker renewal credentials are
stored separately; using one flow does not bypass sign-in in the other.

**How Kafes identifies the PC.** The address authenticates the Tailcat server,
so use an address for the PC itself. A gateway that forwards RDP to another
machine cannot establish that machine's identity this way. Before opening
Microsoft sign-in, Kafes reads the current Windows device certificate over
the authenticated tunnel. It checks the certificate's validity, server use
and device identity, then requires the exact same certificate for the RDP
session and its reconnects. A new sign-in can pick up a renewed certificate
for the same tenant and device. If you rebuild the PC or change its Tailcat
key, paste the trusted address again. Verify the new identity with your
administrator before accepting **Use New Pairing**. A cancelled or failed
sign-in leaves the saved identity unchanged.

#### Optional administrator pairing

Existing pairings still verify the [rotating Windows device certificate](https://learn.microsoft.com/en-us/entra/identity/devices/faq)
against the saved issuer, tenant and device. To pin the issuer independently
of Tailcat, run [pair.ps1](windows/pair.ps1) alongside [entra.ps1](windows/entra.ps1)
on the trusted PC and paste the full secret `tc…#…` value into **Tailcat**.
If a PC is rebuilt or an enrolled issuer changes, verify the replacement
with your administrator before accepting **Use New Pairing**.

The Mac app ignores client IDs in imported pairings, including values exported
with `entra.ps1 -ClientId`. To select an approved registration, set
`KafesEntraClientID` in [app/Info.plist](app/Info.plist) before building.
Otherwise, Kafes reuses a client ID previously verified for the same tenant
and device or uses the default in [entra.rs](crates/kafes-core/src/entra.rs).

When the client ID changes, sign in again. Microsoft gives the same user
[a different subject ID for each registration](https://learn.microsoft.com/en-us/entra/identity-platform/id-token-claims-reference).
Before choosing **Use New Registration**, confirm the account and client ID
with your administrator. This allows the new registration to use your saved
launchers. If you enrolled with an older Kafes build, Kafes may also ask
you to sign in with the previous registration to verify the original account.
On a shared PC, if that verification fails, use the updated Kafes build with
your original client ID once before switching. Kafes remembers each binding
only after Windows connects. **Forget Sign-In** removes the renewal credential
but preserves these identity checks.

## Share devices with Windows

Enter the PC name, then open **Sharing** before connecting. All four options
start off. A shared device is available to Windows apps throughout the session.
Disconnect and change the settings before starting a new session.

- **Microphone and camera.** Kafes remembers these switches for each PC and
  port, separately for Direct and Tailcat. Enter the Tailcat address before
  choosing devices. A new address starts with sharing off, and Kafes saves
  the choices for a new Entra pairing only after Windows connects.
  Allow access when macOS asks. You can change the permissions in
  **System Settings → Privacy & Security**. You can share the microphone with
  playback off. If Windows doesn't list a recording device, try reconnecting
  with playback enabled. Use headphones to avoid echo. The camera uses the
  Mac's default device, scales its picture to 720p and requires hardware
  H.264 encoding.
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

## Start menu

Click the four-pane **Windows Start** icon in the Mac menu bar, even when another
app is in front. Choose **Connect to Windows…** to bring back the connection window.

Once connected, start File Explorer, Calculator, Notepad or Paint directly. The
menu also lists [saved launchers](#dock-icons-and-spotlight) for this PC and
Windows account. Choose **All Apps** to start any app installed on the PC by name,
or **Run Program…** to enter a program name or path. These apps open in the same
session.

Kafes reads the installed apps and their icons shortly after you open the first Windows app
and keeps them for next time. To get them, Kafes runs PowerShell on the PC once per
connection. Until there is a list, or if the PC blocks PowerShell or drive redirection
or **Open Mac files in Windows apps** is off in Settings, **All Apps…** opens the apps
in a Windows File Explorer window instead.

Choose **Switch to Windows Desktop** for the entire desktop, including the
taskbar and Start menu. Resize the Mac window or use the green button for
native full screen. Windows adjusts its resolution to fit. If the PC doesn't
support live resizing, Kafes may reconnect and then scale the desktop
locally. Choose **Switch to Windows Apps** to return to individual Mac windows.
Closing the desktop window disconnects.

Switching between apps and the desktop reconnects to the same PC and account.
Kafes reuses your current sign-in when possible. Windows decides whether to
resume your existing session and may ask you to sign in again. Save your work
before switching if you need to keep it.

To add an app you have open, Control-click its Dock icon and choose **Keep in Start
Menu**. The same menu removes it again.

Choose **Customize Start Menu…** to change the rest. Drag apps to reorder them, and
click ✕ or press Delete to remove one. **Add App…** finds open, installed and removed
apps by name, and also takes a program name or full path. Click **Save** when you are
done. Kafes remembers the list separately for each PC and Windows account. Removing an
app leaves its Dock and Spotlight launchers alone. **Restore Defaults** brings back
the four built-in shortcuts and all saved launchers.

## Keyboard shortcuts

| Shortcut | What it does |
| --- | --- |
| ⌘ + key | Sent to Windows as Ctrl + key. You can turn this off in Settings. |
| ⌘← · ⌘→ | Start and end of the line (Home, End) |
| ⌘↑ · ⌘↓ | Start and end of the document (Ctrl + Home, Ctrl + End) |
| ⌥← · ⌥→ | Previous and next word (Ctrl + ←, Ctrl + →) |
| ⌥⌫ · ⌥⌦ | Delete a word (Ctrl + Backspace, Ctrl + Delete) |
| ⌘Q | Closes the Windows window in front, so its app can ask to save |
| ⌥⌘Q | Quits Kafes. The Windows apps keep running on the PC. |
| ⌘M · ⌘H · ⌘` | Minimize, hide and switch windows, as in any Mac app |
| ⌃⌘F | Full screen in a Space of its own, and back |
| ⌘, | Kafes Settings while the menu bar says Kafes. A Windows app with its own Dock icon gets Ctrl + , instead. |

Add ⇧ to a movement shortcut to select text. The four rows for editing text need **Send ⌘
as Ctrl**, and you can turn them off on their own with **Mac text editing shortcuts** in
Settings, for example to use Alt + ← in a browser. Windows Terminal and other terminals
with their own Dock icon always get the keys as you press them.

In Windows apps, the **Edit** menu sends the Windows shortcuts for its commands, and
**Window → Zoom** maximizes a window or fills the display it is on.

**Window → Enter Full Screen** (⌃⌘F) moves a window you can resize to a Space of its own, as
in Mac apps. Leaving full screen returns it to its old place and size. The Windows maximize
button and double-clicking the title bar still maximize the window in the current Space, and
end full screen if it was on. Windows apps that have a full screen mode of their own, often
F11, use it inside the current Space.

Kafes asks Windows to use the corresponding keyboard layout for common Mac input
sources. If you change layouts while using Windows Desktop, Kafes sends the
characters you type as Unicode and keeps shortcuts as physical keys. While the
layout differs from the one you connected with, use left Option for Windows Alt
shortcuts and right Option for special characters. Mac input methods compose
locally. The candidate window follows the caret when Windows reports it.

## Dock icons and Spotlight

With per-app Dock icons enabled, Kafes saves a launcher under
`~/Applications/Kafes/<PC>/` for each program you request that Windows confirms
it started. Find it in Spotlight or drag it to the Dock. In Windows Apps mode,
opening the launcher starts the program on the matching PC and account. Otherwise,
Kafes fills in the connection window for confirmation or asks you to disconnect
from a different session first. The launcher contains no password.

Windows apps Kafes cannot match to a launcher get a separate Dock bundle under
`~/Library/Application Support/Kafes/Apps/<PC>/`.

Quitting one of them (⌘Q, or Quit in the Dock) closes that app's windows on Windows, so it
can still ask to save. Windows that Windows does not attribute to an app stay with Kafes
itself.

To open another window of an app that has a launcher, Control-click its Dock icon and
choose **New Window**.

To keep every window in Kafes instead, turn off **Show each app in the Dock** in
**Kafes → Settings…**.

### Open Mac files

Drop files on the Dock icon of an app that has a launcher, or on **Kafes** itself to open
them with the program Windows uses for them. Launchers for Notepad, Paint, Word, Excel,
PowerPoint and Acrobat are also under **Open With** in Finder for the files they are known
for. If you are not connected, the files open once you are. A launcher made by an earlier
version of Kafes takes files after you start its program once.

Windows gets a copy, not the folder the file is in. It finds the copies you opened on that PC
in `\\tsclient\Kafes`. Once a Windows app has written and closed the file, Kafes
writes the change to the original, wherever you have moved it since, and macOS keeps the
previous version for **File → Revert To** where the disk supports it. A save that a lost
connection cuts short leaves the original alone. If the original changed on the Mac as well,
Kafes keeps both and saves the Windows version beside it as `<name> (Windows)`. Unused
copies go away after a week.

**Save As** makes a new file that Kafes does not follow. Save it in a shared Mac folder
(`\\tsclient\Mac`) or on the PC, not in `\\tsclient\Kafes`.

This needs Windows Apps mode and a PC that allows drive redirection. Turn it off with
**Open Mac files in Windows apps** in **Kafes → Settings…**.

### Drop files into a window

Drop Mac files on a Windows window to paste them where its cursor or selection is, as if you
had copied them in File Explorer. First click the message, document or folder they should go
to: where in the window you drop them makes no difference. It takes a few seconds. If you click
or type in Windows before then, Kafes leaves the files on the Windows clipboard for you to paste.
A program that takes no pasted files ignores them.

The program gets copies, as [above](#open-mac-files), with the same requirements. The PC must
also allow PowerShell. Folders cannot be dropped. The files stay on the Windows clipboard, and
if you share files through the clipboard, they also replace what is on the Mac's.

## Trackpad gestures

Pinch to zoom in Windows apps that zoom with Ctrl and the mouse wheel, such as browsers and
Office. Swipe left or right with three fingers to go back and forward, like the side buttons
of a mouse. For that, set **System Settings → Trackpad → More Gestures → Swipe between pages**
to three fingers. Swipes with two fingers scroll.

## Video and calls

When a Windows app asks Windows to keep the display on, as for a video or a call, Kafes keeps
your Mac's display from going to sleep until the app is done or the connection ends. This
needs Windows Apps mode.

## Tray icons and notifications

Icons that Windows apps put in the notification area appear in the Mac menu bar while you're
connected in Windows Apps mode. Click one, double-click it or Control-click it for its menu,
as you would in Windows.

The balloons those icons show arrive as Mac notifications, after macOS asks once whether to
allow them. Clicking a notification tells the Windows app. Kafes does not turn other Windows
notifications into Mac ones.

To hide the icons and their notifications, turn off **Show tray icons in the menu bar** in
**Kafes → Settings…**.

## Shortcuts

Kafes adds two actions to the Shortcuts app and to Spotlight:

- **Connect to PC** connects to a PC you connected to before.
- **Open Windows App** opens an app from the Start menu of such a PC, and connects to it
  first if needed. To offer another program, add it to the [Start menu](#start-menu).

Kafes asks for the password or the Microsoft sign-in as usual when it has none saved. While
it is connected to a different PC or account, the actions ask you to disconnect first. They
only offer the PCs and programs you already use in Kafes.

## Limitations

- **Displays are one big screen to Windows.** Double-clicking a title bar maximizes a window
  to the main display, wherever it was; use **Window → Zoom** to fill another one. All
  displays share one scale, and ones that would make the desktop larger than 8192 pixels
  either way are left out. The full desktop follows its Mac window.
- **No generic USB passthrough.** You can share a camera, a folder and a printer.
- **Dragging files out of a window does not work.** Use a shared folder or the clipboard.
- **Server support varies.** Windows policies can disable clipboard transfer, audio or device sharing.
  Some Windows app IDs cannot be matched to a pinned launcher.
- **Permission prompts after rebuilding.** With the default ad hoc signature, macOS may
  ask for Keychain, microphone or camera access again. `scripts/build.sh`
  shows how to use the same identity across builds.

Found something broken? [Open an issue](https://github.com/sozercan/kafes/issues).

## License

[MIT](LICENSE)
