# Build Kafes

You need Xcode with Swift 5.10 or later, and Rust through [`rustup`](https://rustup.rs).

```sh
git clone https://github.com/sozercan/kafes.git
cd kafes
scripts/build.sh
open build/Kafes.app
```

`rustup` installs the pinned Rust toolchain on the first build. Move `build/Kafes.app` to
`/Applications` if you like.

The build also makes the Windows helper for
[notifications](using-windows-apps.md#notifications-of-all-windows-apps), and downloads the
import libraries for it from Rust once.

## Tailcat

To build the bundled [Tailcat](tailcat.md) helper you also need macOS 14 or later, Swift 6
and Go 1.27.4 or later.

The build includes Tailcat automatically when those tools are available.
Use `KAFES_TAILCAT=1 scripts/build.sh` to require it or `KAFES_TAILCAT=0 scripts/build.sh`
to build with direct connections only.

`scripts/build-setup.sh` makes `build/setup/KafesHelperSetup.exe`, the
[Kafes Helper](tailcat.md#set-up-the-pc) for the PC, on the Mac. It contains the Tailcat server
that Tailscale publishes for Windows, which the script downloads once and checks.

## Signing

With the default ad hoc signature, macOS may
ask for Keychain, microphone or camera access again. `scripts/build.sh`
shows how to use the same identity across builds.

A build with the Company Portal broker needs more; see
[Microsoft Entra sign-in](entra.md#optional-company-portal-broker).

## Run without Windows

`scripts/run-mock.sh` runs Kafes against a fake Windows PC with toy windows.

For changes to the mock host itself, `cargo test --locked -p kafes-mockhost --lib` also
works on Linux. The end-to-end `session` tests use the Mac client and run on macOS.
