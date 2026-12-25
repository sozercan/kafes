# Kafes on iPad and iPhone Duo

This is a prototype. It connects to a Windows PC on your network and shows its apps or its
whole desktop in full screen. You build it yourself; it is not in the App Store.

## Build and install

You need a Mac with Xcode 27.1 or later, and Rust through [`rustup`](https://rustup.rs).
The app runs on iOS and iPadOS 17 or later.

1. [Set up Windows](../README.md#2-set-up-windows) first.
2. Open `ios/Kafes.xcodeproj` in Xcode.
3. Select the **Kafes** target, then **Signing & Capabilities**, and choose your team.
   If Xcode says the bundle ID is taken, change it.
4. Connect your iPad or iPhone, choose it at the top of the window and click **Run**.

Xcode builds the Rust core by itself. With a free Apple account the app stops opening after
7 days; run it from Xcode again to renew it.

## Apps and windows

Choose **Windows apps** or **Windows desktop** before you connect, or switch later from the
Kafes button. Switching reconnects.

Each Kafes window shows one Windows app at the size of that window. To see two side by side:

- **iPad:** choose **New Window** from the Kafes button.
- **iPhone Duo:** open it in landscape and put Kafes in Split View twice.

The round Kafes button also has the keyboard, the open Windows apps and **Disconnect**. Drag
it out of the way.

## Touch, trackpad and keyboard

| To | Touch directly | Use as trackpad |
| --- | --- | --- |
| Click | Tap | Tap, at the pointer |
| Right-click | Touch and hold, or tap with two fingers | The same |
| Drag | Touch and hold, then move | The same |
| Scroll | Swipe | Swipe with two fingers |
| Zoom the picture | Pinch | Pinch |
| Move around while zoomed in | Swipe with two fingers | Move the pointer |

A mouse, a trackpad and Apple Pencil work too. When an iPhone Duo is partly folded like a
laptop, Windows is above the fold and a trackpad below it.

With a hardware keyboard, ⌘ is Ctrl and the left ⌥ key is Alt. The bar above the on-screen
keyboard has Ctrl, Alt, Shift and Win for the next key you type.

## What is missing

- The clipboard, files, printer, camera and microphone.
- [Tailcat](tailcat.md) and [Microsoft Entra sign-in](entra.md).
- Input methods that compose text, such as for Chinese or Japanese.
- Multi-touch in Windows. Touches work as a mouse.
- iOS stops Kafes soon after you leave it. It reconnects when you return.

## Test

`scripts/test-ios.sh 'iPhone Duo'` runs the tests in a simulator against a fake Windows PC and
keeps screenshots in `build/ios`.
