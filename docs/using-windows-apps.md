# Use Windows apps on your Mac

## Start menu

Click the four-pane **Windows Start** icon in the Mac menu bar, even when another
app is in front. Choose **Connect to Windows…** to bring back the connection window.

Once connected, start File Explorer, Calculator, Notepad or Paint directly. The
menu also lists [saved launchers](#dock-icons-and-spotlight) for this PC and
Windows account. Choose **All Apps** to start any app installed on the PC by name,
or **Run Program…** to enter a program name or path. These apps open in the same
session. For paths with spaces, you can paste the result of **Copy as path** in Windows
File Explorer directly into **Run Program…**, including the quotes.

The number beside the PC, such as **45 ms**, is how long Windows takes to answer Kafes. What you type
in Windows shows up about this much later than in a Mac app. Kafes measures it while the menu is open
and a Windows app has a window, but not with Windows Desktop.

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

Windows keeps one session for Windows Apps and another for Windows Desktop and the PC's own
screen, and does not let them share one. Switching or disconnecting leaves both signed in. A
program that still runs in the other session, such as Microsoft Edge, may then not open in this
one. When you open a Windows app and another session of yours is there, Kafes offers to sign
out of it, which closes everything in it. If you keep the session, Kafes does not ask about it
again until you restart Kafes. This needs **Open Mac files in Windows apps** turned on and a PC
that allows PowerShell.

To add an app you have open, Control-click its Dock icon and choose **Keep in Start
Menu**. The same menu removes it again.

Choose **Customize Start Menu…** from Start, the Kafes Dock menu or **File** in Kafes.
Drag apps to reorder them, or select one and press ⌥⌘↑ or ⌥⌘↓. Click ✕ or press Delete
to remove one. **Add App…** (⇧⌘N) finds open, installed and removed apps by name,
executable or path, and also takes a program name or full path. Click **Save** when you are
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

## Open Mac files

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

### Share your Mac screen in a call

Teams on the PC can only share what is on the PC. To show others a window or screen of your
Mac, turn on **Share Mac screen as a camera** under **Sharing** before you connect. This needs
macOS 14 or later. Then, in the call:

1. Choose **Share → Content from camera** in Teams, and **Video** if it asks for a type.
2. Select **Mac Screen** as the camera. macOS asks which window, app or screen to show. Until
   you choose, Kafes sends only a note that asks you to.
3. Click **Share** in Teams.

The Mac's menu bar shows a purple icon for as long as something is shared, where you can change
or stop it. Teams may only offer this with two cameras, so share the camera of your Mac too. In
apps without such a command, choose **Mac Screen** in place of your camera. Others see up to
1080p, without the Mac's sound.

## Tray icons and notifications

Icons that Windows apps put in the notification area appear in the Mac menu bar while you're
connected in Windows Apps mode. Click one, double-click it or Control-click it for its menu,
as you would in Windows.

The balloons those icons show arrive as Mac notifications, after macOS asks once whether to
allow them. Clicking a notification tells the Windows app.

To hide the icons and their notifications, turn off **Show tray icons in the menu bar** in
**Kafes → Settings…**.

### Notifications of all Windows apps

Chat messages, mail and reminders from Windows apps can arrive as Mac notifications too. Turn on
**Show the notifications of all Windows apps** in **Kafes → Settings…** and connect again. A
click opens the app, but not the message in it. When you dismiss a notification on the PC, or its
app takes it back, it also goes away on the Mac. Kafes shows only what arrives while you are
connected.

Remote Desktop does not forward these, so Kafes runs a small helper of its own on the PC. It needs
Windows Apps mode, **Open Mac files in Windows apps** turned on, and a PC that allows PowerShell.

- **What it does.** Kafes copies `KafesHelper.exe` to `%LOCALAPPDATA%\Kafes` when you open an app
  and starts it as you, without administrator rights. It reads the notifications, only talks to
  Kafes, over the Remote Desktop connection, and ends with the connection.
- **On a work PC, ask first.** The helper has no Windows code signature. Security software may
  block or report it, and Kafes tells you if it cannot start.
- **If nothing arrives.** Windows can hide notifications from other apps. On the PC, open
  **Settings → Privacy & security → Notifications** and let apps and desktop apps access them.
  Apps that you turned off in **Settings → System → Notifications** stay quiet. Windows
  also sends them only to the session that you signed in to first, such as Windows Desktop or the
  PC's own screen. Signing out there is not enough: sign out of Windows Apps too and connect
  again. Kafes offers both when it notices.

To remove the helper, turn the setting off and delete that folder.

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
- **No generic USB passthrough.** You can share a camera, the Mac's screen, a folder and a printer.
- **Dragging files out of a window does not work.** Use a shared folder or the clipboard.
- **Server support varies.** Windows policies can disable clipboard transfer, audio or device sharing.
  Some Windows app IDs cannot be matched to a pinned launcher.
