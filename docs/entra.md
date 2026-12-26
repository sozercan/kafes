# Microsoft Entra sign-in

Kafes can sign in to Windows with a work account [through Tailcat](tailcat.md).
This experimental option requires an Entra-joined Windows PC and a public client
registration approved for the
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

## Sign in with a Tailcat address

1. [Install Kafes Helper on the PC](tailcat.md#set-up-the-pc) and transfer its pairing code
   privately. You can also run your own Tailcat server directly on the Windows PC or VM.
   Get its secret `tc…` address from that PC or a trusted administrator.
2. Choose **Tailcat** and **Sign in with Microsoft Entra**. Enter your primary
   work email in **User name**.
3. Paste the pairing code into **Tailcat**, which also fills in **PC**, and click
   **Sign In**. For your own server, enter the Windows computer name in **PC**, with
   a port if needed (for example, `DESK-42:3390`), and paste the `tc…` address.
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

## Safari passkeys without Apple signing

Set `KafesEntraBrowser` in [app/Info.plist](../app/Info.plist) to select the flow:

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

## Optional Company Portal broker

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

In [app/Info.plist](../app/Info.plist), set `KafesEntraClientID` and `KafesEntraRedirectURI`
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

## Optional administrator pairing

Existing pairings still verify the [rotating Windows device certificate](https://learn.microsoft.com/en-us/entra/identity/devices/faq)
against the saved issuer, tenant and device. To pin the issuer independently
of Tailcat, run [pair.ps1](../windows/pair.ps1) alongside [entra.ps1](../windows/entra.ps1)
on the trusted PC and paste the full secret `tc…#…` value into **Tailcat**.
If a PC is rebuilt or an enrolled issuer changes, verify the replacement
with your administrator before accepting **Use New Pairing**.

The Mac app ignores client IDs in imported pairings, including values exported
with `entra.ps1 -ClientId`. To select an approved registration, set
`KafesEntraClientID` in [app/Info.plist](../app/Info.plist) before building.
Otherwise, Kafes reuses a client ID previously verified for the same tenant
and device or uses the default in [entra.rs](../crates/kafes-core/src/entra.rs).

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
