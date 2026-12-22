# Contributing to Kafes

See the [requirements](README.md#requirements) and [build instructions](README.md#install).

## Local code signing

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
type to draw squares, and click the red box to close it.

## Build Safari passkey sign-in

Choose a [browser mode and registered callback](README.md#safari-passkeys-without-apple-signing)
in [Info.plist](app/Info.plist). Use your own approved registration for deployment.

```sh
KAFES_TAILCAT=1 scripts/build.sh
swift test --package-path app --filter 'EntraSystemBrowserTests|ConnectWindowTests.test(Safari|ConfiguredSafari|UnconfiguredBroker)'
```

## Build with the Company Portal broker

For [Company Portal](README.md#optional-company-portal-broker), use a managed Mac
with macOS 14 or later and Enterprise SSO enabled for the work account and system
browser. Set `KafesEntraBroker` to `true` in [Info.plist](app/Info.plist).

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
3. Run `KAFES_TAILCAT=1 scripts/build.sh`.

## Check Company Portal sign-in separately

For an offline [broker check](broker/), leave the signing settings unset.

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
check, enter the same values and choose **Check Silent Renewal**.

## Tests

The [CI workflow](.github/workflows/ci.yml) lists the automated checks.
The app tests briefly open windows.

```sh
cargo test --workspace --locked                     # core and mock sessions
cargo test --locked -p ironrdp-egfx --lib            # patched graphics compositor
scripts/build.sh && swift test --package-path app   # the app against the mock host
```

On a Mac with many cores, `swift test --package-path app --parallel` finishes
sooner. With few cores it is slower, because each test starts its own process.

With Tailcat enabled, run `scripts/test-tailcat.sh` after building the app.
For the credential rotation test, unlock the login Keychain. It uses a synthetic
credential in a separate service.

```sh
cargo test --locked -p kafes-core keychain_saves_rotates_and_forgets_one_account -- --ignored
```

## Scroll performance

Measure scrolling and pixel conversion locally.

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

Compare gaps between `Scroll applied` and `Layer updated` events. Measure the
first response and the time to settle after the last scroll separately.
Enable Reduce Motion to bypass interpolation.

## Checks with a Windows PC

- Exercise menus, dialogs, focus across Dock apps, local resize, minimize and
  reconnect after sleep. Check window edges at Retina scale.
- Play both AVC420 and AVC444 video from Windows and verify remote audio playback.
- Switch layouts, try both ISO keys beside 1 and left Shift, compose with an
  input method and check the caret. Try ⌘ shortcuts and transfer text, images and
  files through the clipboard.
- Verify the trust prompt after changing the PC certificate.
- [Entra sign-in through Tailcat](README.md#microsoft-entra-sign-in-through-tailcat):
  use an authorized public client and the PC's P2P certificate. Check that the
  system browser or Safari can sign in and that an authorized RemoteApp launches.
  Test cancellation and a fresh connection after Windows renews its certificate.
- With **Keep me signed in** selected, quit Kafes and reconnect through a saved
  launcher. When the tenant permits renewal, verify the app opens without a
  browser. After **Forget Sign-In**, check that the next connection opens
  Microsoft sign-in again.
- With a signed broker build, confirm the offered sign-in methods in Company
  Portal, authorize the same account through browser SSO and launch a RemoteApp.
  Repeat after restarting Kafes. Check that cancellation, unavailable browser
  SSO and a different browser account all stop the connection.
- Record with playback both off and on. Open and close a recording
  app while moving a window. For latency measurements record the Mac input and
  output devices, Windows packet size, playback block cadence and loopback delay.
- Start, stop and reopen the remote camera preview under graphics load.
- Read and write a disposable shared folder and print a test page to
  **Mac Printer** from a Windows host with Microsoft Print to PDF installed.
  Check the job in Print Center and verify that a refused submission shows an
  alert. Verify both devices disappear on a fresh sign-in with sharing off.
