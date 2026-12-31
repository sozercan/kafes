# Troubleshooting Kafes

On the Mac, open **Help → Troubleshooting** when the menu bar says Kafes.
Click the four-pane **Windows Start** icon to check the PC name and connection status.

## I can’t connect

| What you see | What to try |
| --- | --- |
| No connection window | While disconnected, choose **Connect to Windows…** from Windows Start or the Kafes Dock menu. |
| Direct connection times out | Wake the PC. Check **Settings → System → About** on Windows for its device name and edition. Home cannot accept Remote Desktop. On the same network, try the PC’s IP address in place of its name. For a custom port, enter `office:3390`, for example. |
| Windows rejects the sign-in | Use the Windows password rather than a PIN. For `CORP\alex`, put `alex` in **User name** and `CORP` in **Options → Domain**. Ask the PC administrator to check membership in **Remote Desktop Users**. |
| The Tailcat option is missing | Check for macOS 14 or later and a [build with Tailcat](building.md#tailcat). On iOS, building without Go gives you direct connections only. |
| A pairing code won’t work | Copy the whole code again from [Kafes Helper](tailcat.md#set-up-the-pc) and paste it in **PC**. Keep the Helper window open on the PC to approve the connection. For a previously paired PC, leave **Tailcat** empty to use the saved address. |
| Microsoft sign-in never opens | Kafes checks the tunnel first. Check that the PC is on and has allowed this device, then follow [work account sign-in](entra.md#sign-in-with-a-tailcat-address). |
| The certificate or pairing changed | Cancel and verify the PC and change with its administrator before reconnecting. See [certificates](connecting.md#passwords-and-certificates) and [pairings](entra.md#sign-in-with-a-tailcat-address). |

## I’m connected, but an app won’t open

1. If Start says **Switch to Windows Apps**, you’re in desktop mode. Save your work before
   switching: Kafes reconnects and Windows may use a different session.
2. Try **Run Program… → notepad.exe**. If that opens, check the other program’s path or
   choose **All Apps → Open in File Explorer…** to see the current Windows list. If you see
   **All Apps…** instead, choose it directly. The Mac list needs [PowerShell and file sharing](using-windows-apps.md#start-menu).
3. If Windows is still signed in at the PC, save your work there and **sign out** rather than
   locking it. Disconnecting leaves apps running. Some programs can run in only one session.
   Signing out closes the programs in that session.

If the windows are dim and ignore input, check the network first. Kafes waits for it to return,
then [tries to reconnect](connecting.md#lost-connections). For a distorted picture while connected,
turn off **Kafes → Settings → Show H.264 video with the GPU** and reconnect. If that does not help, turn off
**Hardware H.264 decoding** too.

## Files, calls and printing

| Symptom | What to check |
| --- | --- |
| I can paste text but not pictures | In **Options → Clipboard**, select **Text, images and files** before connecting. On iOS choose **Settings → Clipboard → Text and images**. |
| I dropped a file and nothing happened | Click the intended destination in the Windows app and paste. Typing or clicking during a [drop](using-windows-apps.md#drop-files-into-a-window) can leave the file on the Windows clipboard. |
| My edits didn’t reach the Mac | Close the document in Windows. Look beside the original for a **(Windows)** copy if both changed. **Save As** makes a separate file; use a [shared folder](using-windows-apps.md#open-mac-files) for that. |
| I can’t find my shared folder | In File Explorer’s address bar enter `\\tsclient\Mac` for a Mac or `\\tsclient\Files` for an iPad or iPhone. Choose the folder again after disconnecting on Mac or closing Kafes on iOS. |
| The microphone or camera disappeared | Select the PC and connection route first, then check **Sharing**. Direct and Tailcat remember devices separately. After granting access in **System Settings → Privacy & Security**, turn the device back on and connect again. |
| Teams only offers the Windows screen | Enable both the camera and screen as a camera before connecting. Choose **Share → Content from camera** and pick [Mac Screen](using-windows-apps.md#share-your-mac-screen-in-a-call) or [Kafes Screen](ios.md#share-one-windows-app-or-the-screen-of-the-device). |
| The job didn’t print | On Mac, check the default printer and Print Center. On Windows, select **Mac Printer** and check for the **Microsoft Print to PDF** driver. On iOS, select **Kafes Printer** to get the print sheet. |

## Still stuck?

[Open an issue](https://github.com/sozercan/kafes/issues/new) with the Kafes and OS versions,
Direct or Tailcat, Apps or Desktop, and the steps that reproduce the problem. On Mac, you can
select and copy the connection message. Omit passwords, pairing codes, sign-in URLs and private
account details.
