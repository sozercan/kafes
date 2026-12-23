# Connect through Tailcat

[Tailcat](https://github.com/tailscale/tailcat) reaches a PC without opening its Remote
Desktop port to the internet. It needs macOS 14 or later on the Mac and a Tailcat server on
the PC. To sign in with a work account, see [Microsoft Entra sign-in](entra.md).

[Set up Windows](../README.md#2-set-up-windows) first. You can keep inbound RDP closed to the internet.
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
