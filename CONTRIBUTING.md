# Contributing to Kafes

Thanks for helping. This guide covers building Kafes, running it without Windows, the
tests, and how the code is laid out. For using Kafes, see the [README](README.md).

## Setup

You need:

- An Apple Silicon Mac with macOS 13 or later.
- Xcode with Swift 5.10 or later.
- Rust through [`rustup`](https://rustup.rs), which installs the toolchain pinned in
  [`rust-toolchain.toml`](rust-toolchain.toml).

Build and open the app:

```sh
scripts/build.sh        # builds build/Kafes.app
open build/Kafes.app
```

For [Tailcat](README.md#connect-through-tailcat), use macOS 14 or later, Swift 6
and Go 1.27.4 or later. `KAFES_TAILCAT=1 scripts/build.sh` builds the arm64 helper
from [TailcatKit 0.8.0](https://github.com/tailscale/tailcat/tree/v0.8.0/swift).

### Local code signing

Builds use ad hoc signing by default. To keep a stable identity across rebuilds,
choose a valid certificate in your login keychain and save its SHA-1 fingerprint
in the clone's local Git configuration:

```sh
security find-identity -v -p codesigning
git config --local kafes.signingIdentity "YOUR_CERTIFICATE_FINGERPRINT"
```

The app and its helpers use that identity in all worktrees of this clone.
The setting stays on your Mac. Run `git config --local --unset kafes.signingIdentity`
to restore the default. `KAFES_SIGN_IDENTITY` overrides this setting for one
build, including offline builds with MSAL.
Company Portal still requires the [broker provisioning profile](#build-with-the-company-portal-broker).

## Try it without Windows

```sh
scripts/run-mock.sh                       # desktop bitmap updates
KAFES_MOCK_GFX=1 scripts/run-mock.sh      # separate RemoteApp surfaces
```

This starts the mock host, a fake PC that serves toy windows, and connects Kafes to it.
Drag a window by its title bar, click its body to recolor it, right-click for a popup,
type to draw squares, and click the red box to close it. Graphics mode uses a translucent
border, small dirty rectangles and a graphics reset on resize. Mock sessions disable
clipboard sharing, audio playback, device sharing and persistent launchers.

## Build Safari passkey sign-in

Set `KafesEntraBrowser` in [app/Info.plist](app/Info.plist) to select the
authentication UI. The checked-in mode is `safari-session`, which uses a
standalone macOS [authentication session](https://developer.apple.com/documentation/authenticationservices/authenticating-a-user-through-a-web-service),
not Company Portal or MSAL. It receives the configured custom callback
automatically. Browser sign-in does not require Apple signing, but the selected
public client must permit the callback and your tenant must authorize RDP access.
The checked-in client is Microsoft-owned and intended for evaluation; it is not
a Kafes registration. Use your own approved registration for a deployment you
control.

| `KafesEntraBrowser` | Callback and UI |
| --- | --- |
| `safari-session` | macOS system browser; automatic delivery at `KafesEntraRedirectURI` |
| `safari` | Explicit Safari; automatic delivery at `http://localhost:<ephemeral-port>/`, bound to `127.0.0.1` |
| `safari-native` | Explicit Safari; manual paste of `https://login.microsoftonline.com/common/oauth2/nativeclient` |
| `embedded` (or unset) | Legacy WebKit window; handles the configured callback internally |

For `safari-session`, register the exact callback for the selected client.
The checked-in standalone evaluation configuration uses
`msauth.com.microsoft.rdc.macos://auth`; this is separate from Kafes's own
bundle ID, `dev.kafes.Kafes`. A Kafes-owned broker registration should use
the matching `msauth.dev.kafes.Kafes://auth` instead. For `safari`,
register `http://localhost` without a port or path and set `KafesEntraClientID`
to your public registration. The native HTTPS callback must also be registered
for `safari-native` and older `embedded` builds. The native HTTPS page
redirects to `wrongplace` after about three seconds; do not copy that URL.
`safari-session` and `safari` avoid that page. Manual pasting reads the
clipboard only on the user action and verifies the current OAuth state.
`embedded` can also use the configured custom callback internally.

Build with Safari and no MSAL dependency:

```sh
KAFES_TAILCAT=1 scripts/build.sh
```

Safari uses Enterprise SSO when available on a managed Mac; an interactive
passkey is offered when your tenant enables it and you registered one. This
is separate from the native broker and does not share its Keychain token cache.
To test callback handling and the real loopback listener without contacting
Microsoft:

```sh
swift test --package-path app --filter 'EntraSystemBrowserTests|ConnectWindowTests.test(Safari|ConfiguredSafari|UnconfiguredBroker)'
```

## Build with the Company Portal broker

Tailcat builds include MSAL by default unless a Safari mode is selected. Set
`KafesEntraBroker` to `true` to select it explicitly, or to `false` to use
the configured custom callback in the legacy embedded browser. A custom callback
matching the bundle ID selects the broker by default when Safari is not selected.
The native HTTPS callback is browser-only. To build without linking MSAL, use
`KAFES_ENTRA_BROKER=0 KAFES_TAILCAT=1 scripts/build.sh`. To use
[MSAL with Company Portal](https://learn.microsoft.com/en-us/entra/identity-platform/apple-sso-plugin#applications-that-use-msal)
on macOS 14 or later, use a managed Mac with Enterprise SSO enabled for the
work account and the system browser.

1. Use a dedicated Kafes public client approved for the
   [Remote Desktop resource](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpbcgr/e967ebeb-9e9f-443e-857a-5208802943c2).
   The legacy core default is a Microsoft-owned Windows App client for browser
   sign-in; it is rejected by Company Portal. Replace it with your registration.
   The registered [callback must match the Kafes bundle](https://learn.microsoft.com/en-us/entra/msal/objc/redirect-uris-ios).
   In the build's [Info.plist](app/Info.plist), `KafesEntraClientID` must
   identify that registration and `KafesEntraRedirectURI` must match the bundle.
   Kafes's own bundle is `dev.kafes.Kafes`; its matching callback is
   `msauth.dev.kafes.Kafes://auth`. The checked-in standalone evaluation
   callback is separate and must not be used to configure a Kafes-owned broker.
2. Export `KAFES_SIGN_IDENTITY` with the signing certificate name or hash
   and `KAFES_PROVISIONING_PROFILE` with the path to a macOS profile covering
   your bundle and the team's `com.microsoft.identity.universalstorage` Keychain
   group. Do not use a Microsoft-owned bundle or signing identity for Kafes.
3. Run `KAFES_TAILCAT=1 scripts/build.sh`. Generated Dock apps use a separate executable
   without MSAL or its Keychain entitlement.

Without a provisioning profile, the build can run offline tests but cannot use Company Portal. The
application reports missing client or signing settings; it does not silently
fall back to the embedded passkey window.

Kafes tries an existing RDP renewal credential first. Browser and broker
credentials have separate bindings. When a new grant is needed, MSAL checks
the account and verifies a fresh [HTTP proof](https://github.com/AzureAD/microsoft-authentication-library-for-objc/blob/2.19.2/docs/access_token-pop.md).
Interactive requests include `webauthn=1`. MSAL can use the Enterprise SSO
extension and requests a shared `ASWebAuthenticationSession` for browser UI.
IronRDP must sign the Windows and Entra challenges with its own key. Kafes
opens a system authorization session with `prompt=none` and PKCE for this
second grant. The [system session](https://developer.apple.com/documentation/authenticationservices/authenticating-a-user-through-a-web-service)
receives the callback directly using its `callbackURLScheme` parameter.
The broker and RDP identities must match before Kafes connects.
If browser SSO cannot complete that request, Kafes stops. No tokens or
cookies are copied between the two flows.

## Check Company Portal sign-in separately

The [standalone check](broker/) shares the broker implementation with Kafes.
For offline checks, leave the signing settings unset. The first command also
tests the app with MSAL linked, without activating it for browser callbacks.

```sh
KAFES_ENTRA_BROKER=1 swift test --package-path app --scratch-path app/.build/broker
swift test --package-path broker
scripts/build-entra-broker.sh
build/broker/KafesBroker.app/Contents/MacOS/KafesBroker --check
```

The last command checks the local configuration without contacting Microsoft.
It exits nonzero for the default ad hoc build. For a live check, use the
registration and signing settings above and rebuild the check. Quit Kafes
before launching `build/broker/KafesBroker.app`; both use the same bundle ID.

Enter the tenant UUID, Windows computer name and work email. Choose **Sign In**
and check which authentication methods Microsoft offers. Quit and reopen the
check, enter the same values and choose **Check Silent Renewal**. This requests
a fresh proof without interactive fallback. The check uses MSAL's account cache
and never writes a Kafes RDP credential or connects to Windows.

## Tests

```sh
cargo test --workspace --locked                     # core and mock sessions
cargo test --locked -p ironrdp-egfx --lib            # patched graphics compositor
scripts/build.sh && swift test --package-path app   # the app against the mock host
```

The workspace tests build the debug mock host. Both the app tests and the
packaged smoke test use it unless a release mock host is already present.

After building with Tailcat, run `scripts/test-tailcat.sh`. It starts a Tailcat
0.6.0 server with a local relay and temporary keys, interrupts a mock session,
and checks that the same window returns and accepts input. The PC name is
deliberately unresolvable so a direct connection cannot pass the test.

The app tests open real windows briefly. To measure an overlapping scroll in
a padded RemoteApp surface, AVC420 and AVC444v2 conversion, and the final BGRA
conversion, run

```sh
cargo test --release --locked -p ironrdp-egfx -p kafes-core --lib measure_ -- --ignored --nocapture --test-threads=1
```

These measurements exclude network traffic, decoding, socket delivery and drawing.
For a live session, record the Kafes and Dock app processes together in Instruments
using the os_signpost instrument. Filter for the `Frame pacing` category. Start
from an idle window and compare the first wheel event, delivery to the session,
the first returned pixels and the layer update. Layer updates precede physical
display. During sustained scrolling, compare gaps between events at each stage.
Windows can combine inputs or return several paints for one input.

During vertical scrolling, Kafes can present intermediate images between confirmed
Windows updates. Compare the gaps between `Scroll applied` events with those between
`Layer updated` events. Check the first response and the time to settle after the
last scroll separately. Enabling Reduce Motion on the Mac bypasses interpolation.

## Layout

```
app/                    Swift/AppKit app: windows, input, connection window
crates/kafes-core/      Rust session core on IronRDP, behind a small C interface (include/kafes.h)
crates/kafes-mockhost/  A fake Windows host for development and tests
tailcat/                Optional Swift helper that bridges one TailcatKit connection
windows/                One-time setup for the Windows side
docs/                   Design and the research behind it
```

Kafes parses RDP in Rust using
[the Kafes fork of IronRDP](https://github.com/sozercan/IronRDP/tree/kafes/main).
The fork copies adjacent pixels in runs when scaling RemoteApp windows and
moves overlapping scroll rectangles in place. It handles microphone setup
off the session thread, bounds audio backlog, adapts playback latency to late
audio and lets Kafes register native camera channels. It also accepts a fresh
stream for each connection and retry.
In Tailcat mode the core opens a private socket
pair to the helper, keeping the PC name for TLS and sign-in. For Entra,
the fork accepts either an administrator-pinned issuer or an exact server
certificate obtained through an authenticated Tailcat connection to the PC.

All fork work lives on `kafes/main`. Branch from it for a change and merge the
branch back when it is verified. Take upstream changes by merging `master` into
it rather than rebasing, and never rewrite it: `Cargo.lock` names a commit on
it, and builds use `--locked`.

`Cargo.toml` follows `kafes/main` for every IronRDP dependency. To move Kafes
to the newest commit there, update the lock file, test, and commit it:

```sh
cargo update ironrdp
```

All IronRDP packages come from the one repository, so they move together.

The older branches `kafes/remoteapp-scroll`, `kafes/media-redirection`,
`kafes/tailcat-stream` and `kafes/adaptive-playout` are kept as they were. Each
contains the one before it and `kafes/main` contains them all, so they mark
where each piece of work ends if it is ever proposed on its own.

The Mac side is plain AppKit. [docs/research.md](docs/research.md) covers the prior art and why this
split, and [docs/design.md](docs/design.md) covers the design and what is planned.

### Dock apps

Kafes groups windows by the application ID the server reports. Confirmed program
requests get a persistent launcher under `~/Applications/Kafes/<PC>/`. A matching
launcher doubles as the Dock app. Other apps use bundles under
`~/Library/Application Support/Kafes/Apps/<PC>/`. A bundle runs the Kafes executable
and gets windows over a local socket. Its launch target lives in Kafes preferences
and is scoped to the PC, domain and user.

## What is tested

Kafes is used by hand against real Windows. The automated tests run against the mock host,
so the lists below describe what those tests cover, not what works.

**Covered by automated tests against the mock host:**

- Connect, start a program, and get one borderless Mac window per Windows window, placed
  and drawn where the server put it.
- Windows follow the server when they move, resize and close.
- Desktop bitmap updates and per-window graphics, including alpha, overlapping windows,
  partial paints and graphics resets.
- A transport interruption, cleanup and restoration of the same window without relaunching.
- Key presses reach the server, as do mouse clicks, drags and typed Unicode text in the core.
- Resizing from the Mac side: the server applies the size it accepts.
- Popups such as menus are recognized, and a second program starts in the same session.
- Windows are grouped by the application the server reports, each group goes to its own
  Dock app, and window events and input cross the link between Kafes and a Dock app.
- On a Mac with Kafes closed, `swift scripts/test-packaged-app.swift` starts the
  packaged app against the mock host, checks that the separate Notepad
  Dock app shows a window, and verifies both processes quit together.

**Covered in CI against a real Windows Server 2025 runner:**

- The `test` job connects through Tailcat with Network Level Authentication to the
  `windows-host` job, which runs `windows/setup.ps1`, and starts Notepad as a RemoteApp
  window that Windows paints. The jobs exchange the Mac's key and the server's address as
  artifacts; Remote Desktop stays closed to the network. The test is
  `real_windows_starts_notepad_through_tailcat`, ignored outside that setup.

**Written but not exercised by a test or by hand yet:**

- Mouse and scroll wheel input from real Mac events, and ⌘ sent as Ctrl.
- Dragging a Mac window edge to resize, minimizing to the Dock, and window order and focus
  following the server.
- Moving a window by its title bar, or resizing it by an edge Windows draws, on the Mac
  side. The exchange with the server was checked against Windows 11; the Mac drag was not.
- Pointer shapes, switching Mac layouts and typing through a real Mac input method.
- The key left of 1 and the key next to left Shift on ISO keyboards, which macOS reports
  the other way round.
- Asking to trust a PC's changed certificate.

To test Entra credential storage on a Mac with an unlocked login Keychain, run:

```sh
cargo test --locked -p kafes-core keychain_saves_rotates_and_forgets_one_account -- --ignored
```

The test uses a synthetic credential in a separate service. It launches new
processes to verify that the item survives a restart, rotates and is removed.
Browser and broker credentials have separate bindings. The focused app tests
cover opt-out when Keychain denies deletion and retrying cleanup without blocking
sign-in. They do not require a Microsoft account.

**Needs a real Windows PC, which the tests do not have:**

- [Entra sign-in through Tailcat](README.md#microsoft-entra-sign-in-through-tailcat):
  use an authorized public client and the PC's P2P certificate. Check that the
  system browser or Safari can sign in and that an authorized RemoteApp launches.
  Test cancellation and a fresh connection after Windows renews its certificate.
  Local tests use generated certificates and synthetic sign-in responses.
- With **Keep me signed in** selected, quit Kafes and reconnect through a saved
  launcher. When the tenant permits renewal, verify the app opens without a
  browser. After **Forget Sign-In**, check that the next connection opens
  Microsoft sign-in again.
- With a signed broker build, confirm the offered sign-in methods in Company
  Portal, authorize the same account through browser SSO and launch a RemoteApp.
  Repeat after restarting Kafes. Check that cancellation, unavailable browser
  SSO and a different browser account all stop the connection.
- Reconnecting after sleep.
- Dock apps with real Windows apps: how Windows names apps, their icons, and focus moving
  between Dock apps.
- Windows' own graphics path, where each window can arrive as a separate surface.
- Cropping the invisible resize borders that Windows 10 and 11 put around windows.
- Real menus, tooltips, dialogs and multi-window apps such as Office.
- H.264 playback with Windows AVC420 and AVC444 streams. The local VideoToolbox tests use
  generated samples.
- End-to-end text, image and file clipboard transfer, Windows audio playback and
  caret positioning in Windows editors.
- Microphone recording with playback both off and on. Open and close a recording
  app while moving a window. For latency measurements record the Mac input and
  output devices, Windows packet size, playback block cadence and loopback delay.
- Remote camera preview, stop and reopen under graphics load. The automated
  encoder test uses synthetic frames and never opens the camera.
- Reading and writing a disposable shared folder and printing a test page to
  **Mac Printer** from a Windows host with Microsoft Print to PDF installed.
  Check the job in Print Center and verify that a refused submission shows an
  alert. Verify both devices disappear on a fresh sign-in with sharing off.

If you have a real Windows PC or VM, trying any of these and reporting what happens is
one of the most useful ways to help.

## Pull requests

- Keep changes focused, and add or update tests for behavior you change.
- Run the tests above before opening a pull request.
- Use [Conventional Commits](https://www.conventionalcommits.org) for commit messages and
  pull request titles, such as `fix(app): keep connect window controls inside the window`.
- Sign off your commits (`git commit -s`).
