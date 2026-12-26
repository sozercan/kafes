# Connect through Tailcat

[Tailcat](https://github.com/tailscale/tailcat) reaches a PC without opening its Remote
Desktop port to the internet. It needs macOS 14 or later on the Mac and **Kafes
Helper** on the PC. To sign in with a work account, see [Microsoft Entra sign-in](entra.md).

## Set up the PC

1. On the PC, download **KafesHelperSetup.exe** from the
   [latest release](https://github.com/sozercan/kafes/releases/latest) and open it. It is not
   signed, so Windows may show **Windows protected your PC**: click **More info**, then
   **Run anyway**.
2. Click **Set up**, then **Copy pairing code**. Send the code to your Mac privately. Leave
   the window open.
3. In Kafes, paste the code into **PC**. Kafes fills in the PC, your user name and the Tailcat
   address. Enter your Windows password and click **Connect**.
4. The PC asks **Allow this Mac?** and shows a number. If Kafes shows the same number on your
   Mac, save your work on the PC and click **Allow and sign out**.

Windows may take about 40 seconds to show apps the first time. Later, sign out of the PC before
you connect: while you are signed in there, Windows 11 may not open apps on your Mac.

Kafes Helper replaces `setup.ps1`: it turns on Remote Desktop, lets it start single apps, and
keeps a private tunnel open that starts with Windows. The tunnel runs under an account of its own
with few rights. The Windows firewall stays as it is, so you can keep Remote Desktop closed to
the network. Kafes Helper also adds `127.0.0.1 localhost` to the hosts file of Windows. Without it,
Tailcat 0.6.0 [asks the DNS server for that
name](https://github.com/tailscale/tailcat/issues/108), and the wrong answer would send your
connection to another computer.

Open **Kafes Helper** from the Windows Start menu to pair another Mac or to remove the Macs you
allowed. To update it, open a newer download while you are at the PC; your Macs stay allowed.
To remove it, use **Settings → Apps → Installed apps**. Remote Desktop stays on.

To pair from a script, run these in PowerShell as an administrator. The Mac key is what **Copy Mac
key** in Kafes copies. An allowed Mac connects without the question on the PC. The tunnel restarts
for each new Mac, which ends connections through it.

```powershell
.\KafesHelperSetup.exe install --quiet | Out-Host
$helper = "$env:ProgramFiles\Kafes Helper\Kafes Helper.exe"
& $helper allow nodekey:… | Out-Host
$code = & $helper pairing-code | Out-String
```

Keep the pipes: without one, PowerShell does not wait for Kafes Helper or read its answer.
`$LASTEXITCODE` is 0 after each command that worked. Paste the code into Kafes, and keep it
private. If a management tool runs the script, the code has no user name, so enter it in Kafes.

Kafes Helper needs Windows 10 or 11 Pro, Enterprise or Education, and an administrator to set it
up. If your own account is not one, add it to **Remote Desktop Users** on the PC. A PC with
[Smart App Control](https://support.microsoft.com/en-us/windows/security/threat-malware-protection/smart-app-control-frequently-asked-questions),
or one that your organization manages, may not let you run it. Use **Direct** for those.

## Run your own Tailcat server

You can run a Tailcat server of your own instead.
[Set up Windows](../README.md#2-set-up-windows) first.

1. In Kafes, choose **Tailcat** and click **Copy Mac key**. This copies the
   Mac's public `nodekey:…` value.
2. On Windows, allow that key on the [Tailcat 0.6.0 server](https://github.com/tailscale/tailcat/tree/v0.6.0).
   For an existing server, keep its saved key and add the Mac to its allowlist.
   For a new server, replace `nodekey:…` below with the copied value and run
   these commands in PowerShell. `--fixed-region` pins the relay region so
   the saved address still works after a restart. The first command makes
   sure that Tailcat 0.6.0 connects to this PC, and not to what the DNS
   server calls `localhost`; run it as an administrator. Arrange for the last
   command to run at startup under the same account so the server is
   available before sign-in.

   ```powershell
   Add-Content "$env:SystemRoot\System32\drivers\etc\hosts" "`r`n127.0.0.1 localhost"
   tailcat genkey --key=kafes --fixed-region
   tailcat serve --key=kafes --allow=nodekey:… 3389
   ```

3. In **PC**, enter the usual Windows name or IP address, including the port if
   it differs from 3389. Kafes uses this name for certificate checks and Windows
   sign-in. Paste the server's secret `tc…` address into **Tailcat**, enter your
   Windows credentials, and click **Connect**.

## What Kafes saves

Kafes saves the Mac's private identity and each PC's Tailcat address in Keychain,
independently of **Save password in Keychain**. Leave **Tailcat** empty to reuse
a saved address or paste a new one to replace it. Launchers and reconnects use
the selected route. If the tunnel fails, Kafes stops. Choose **Direct** explicitly
to connect over ordinary RDP.
