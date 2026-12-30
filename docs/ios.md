# Kafes on iPad and iPhone Duo

This is a prototype. It connects to a Windows PC on your network and shows its apps or its
whole desktop in full screen. You build it yourself; it is not in the App Store.

## Build and install

You need a Mac with Xcode 27.1 or later, and Rust through [`rustup`](https://rustup.rs). To
connect [through Tailcat](tailcat.md) you also need Go; without it the app connects directly only.
The app runs on iOS and iPadOS 17 or later.

1. [Set up Windows](../README.md#2-set-up-windows) first.
2. Open `ios/Kafes.xcodeproj` in Xcode.
3. Select the **Kafes** target, then **Signing & Capabilities**, and choose your team. Do the
   same for the **Broadcast** target, which shares the screen in calls. If Xcode says the bundle ID
   is taken, change `KAFES_BUNDLE_ID` in the **Build Settings** of the project. Both targets share
   the app group `group.` followed by that ID. If Xcode cannot register it by itself, add it for
   both under **App Groups**.
4. Connect your iPad or iPhone, choose it at the top of the window and click **Run**.

Xcode builds the Rust core by itself. With a free Apple account the app stops opening after
7 days; run it from Xcode again to renew it.

## Away from home

Paste the pairing code from Kafes Helper on the PC into **Name or address**, as on the
[Mac](tailcat.md), and allow the device on the PC. Kafes remembers the PC and connects through
Tailcat from then on. For a Tailcat server of your own, choose **Through Tailcat** and
**Copy Key of This Device**.

## Apps and windows

After the first connection, Kafes starts with the apps of your PC. Tap one to connect and open it, or
**Windows Desktop** for all of Windows. With more than one PC, tap the name at the top to change it.

**Settings**, behind the gear and in the Kafes button, has what you change most: the size of text,
sound, notifications, and what the PC gets. Changes are saved at once. Windows takes them when Kafes
connects, so while you are connected, choose **Reconnect Now** there. Tap a PC in Settings to change
how to sign in to it or to remove it.

Each Kafes window shows one Windows app, which fills it. The search field finds an app, and also runs
a program by its name, its path, or the app ID of a packaged app, such as
`MSTeams_8wekyb3d8bbwe!MSTeams`.
**Go** opens the first result. To run exactly what you typed, tap the **Run** row below
the results. You can paste one quoted path from Windows File Explorer.

To see two side by side:

- **iPad:** choose **New Window** from the Kafes button.
- **iPhone Duo:** open it in landscape and put Kafes in Split View twice.

Once connected, the list of apps shows what is open on top, as it looks now. The round Kafes button
leads back to it with **All Apps**. It also has the keyboard, the open Windows apps and
**Disconnect**, and switches to the desktop, which reconnects. Drag it out of the way.

## Icons on the Home Screen

Touch and hold an app in Kafes and choose **Add to Home Screen…**. iOS lets no app add icons by
itself, so Kafes shows the steps in the Shortcuts app and saves the icon for you.

Touch and hold the icon of Kafes for the four Windows apps that you opened last.

## Calls

Turn on **Microphone** and **Camera** in **Settings**. Kafes
remembers them for each PC, and iOS asks once. In Teams on the PC, choose **Kafes Camera**.

- Kafes removes what the speaker plays from the microphone, so calls work without a headset.
- The front camera is used. On an iPhone Duo it changes with the display you use.
- The sound of a call goes on while you use another app. iOS stops the camera until you return,
  and on some devices also while Kafes shares the screen with another app.

### Share the screen of the device

Turn on **Screen as a camera** in **Settings**. In a call, choose **Share Screen…** from the
Kafes button and start the broadcast. Then choose **Share → Content from camera** in Teams and
select **Kafes Screen**. Teams may offer this only with two cameras, so turn on **Camera** too.
In apps without such a command, choose **Kafes Screen** in place of the camera. iOS shares
everything on the screen, also from other apps, until you stop it or the connection ends. To stop,
choose **Share Screen…** again and tap the button, or use the status bar in another app. Others see
up to 1080p, without sound.

- A broadcast starts only while the **Share Screen** sheet is open, or up to ten seconds after. In
  that time, one from Control Center counts too, as iOS does not tell them apart.
- Without **Play sound** or **Microphone**, iOS suspends Kafes soon after you leave it. The picture
  that others see then stands still, and the broadcast ends after a minute.

## Copy and paste

Copy on one side and paste on the other. **Clipboard** in **Settings** is **Text only**
for each PC until you choose **Text and images** or **Off**.

iOS asks before Kafes may read what another app copied. Kafes reads it only when you paste in
Windows. To stop the question, choose **Settings → Apps → Kafes → Paste from Other Apps → Allow**.
What you copy on the iPhone or iPad stays out of the clipboard history of Windows.

## Files and printing

- **Open a file in Windows:** choose **Open Files…** on the list of apps, or share or open a file
  with Kafes in another app. What Windows saves goes back to the original. If the original changed
  as well, the Windows version goes to **On My iPhone → Kafes** (or **On My iPad**) in the Files app.
- **Share a folder:** choose it in **Settings**. Windows finds it as
  `\\tsclient\Files`, and can read, change and delete what is in it. Do not change the same file from
  another app or device meanwhile, such as one in iCloud Drive: one of the changes can be lost.
- **Print:** turn on **Printer** in **Settings**, and choose **Kafes Printer** in Windows. The print sheet of iOS
  then opens, where you can also save the document as a PDF.

A folder and the printer are shared until you close Kafes. Opening files needs a PC that allows
drive redirection, and Windows apps rather than the desktop.

## All apps, notifications and Shortcuts

- **All apps:** the list of apps includes everything in the Start menu of the PC, a moment after the
  first Windows app is open. It needs a PC that allows PowerShell and drive redirection.
- **Notifications:** with **Windows notifications** in **Settings**, Kafes shows those of all Windows apps, as
  [on the Mac](using-windows-apps.md#notifications-of-all-windows-apps). They arrive while Kafes is
  connected, which ends soon after you leave the app unless a call or other sound goes on.
- **Shortcuts and Siri:** **Connect to PC** and **Open Windows App** work for PCs whose password is
  saved, and with a [work account](#work-accounts).

## Work accounts

**Sign in with Microsoft Entra** in the Tailcat options works as [on the Mac](entra.md), with
Microsoft's page in the browser sheet of iOS. Company Portal is not supported. A shortcut or
an icon on the Home Screen shows that page too when Microsoft asks for it.

## Touch, mouse and keyboard

Windows acts as on a tablet: your fingers go to the Windows app, which decides what they do. A swipe
scrolls a page and draws in Paint, touching and holding is a right-click, and two fingers zoom where
the app can do that. While the on-screen keyboard covers a part of the app, two fingers move the
picture instead.

A mouse, a trackpad and Apple Pencil work too. When an iPhone Duo is partly folded like a
laptop, Windows is above the fold and a trackpad below it.

If a PC takes no touch, your fingers work as its mouse: tap to click, swipe to scroll, touch and hold
to right-click or, when you then move, to drag. Two fingers zoom the picture.

With a hardware keyboard, ⌘ is Ctrl and the left ⌥ key is Alt. The bar above the on-screen
keyboard has Ctrl, Alt, Shift and Win for the next key you type.

## What is missing

- Input methods that compose text, such as for Chinese or Japanese.
- iOS stops Kafes soon after you leave it. It reconnects when you return.

## Test

`scripts/test-ios.sh 'iPhone Duo'` runs the tests in a simulator against a fake Windows PC and
keeps screenshots in `build/ios`.
GitHub Actions also uses Notepad on a real Windows PC through Tailcat.
