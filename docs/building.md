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

## Test the PC tools without building the apps

For the notification protocol, hosts file and tunnel settings, use **Test PC tools (unit)**
in T3 or run this on Linux or macOS:

```sh
cargo test --locked -j 2 -p kafes-helper -p kafes-setup
```

This runs the portable tests, not the Windows installer or a Remote Desktop session.
For Windows-only code, also check the target that the PC runs:

```sh
cargo clippy --locked -j 2 -p kafes-helper -p kafes-setup --target x86_64-pc-windows-gnullvm -- -D warnings
```

The two-job limit is for shared machines. Each Cargo invocation has its own limit, so
run these in sequence and reuse the same checkout between edits. Run benchmarks apart
from builds so they don't compete for the same CPUs.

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

### Measure RemoteApp pixel conversion

On a Mac, run the same release benchmark on each revision, with no other builds running:

```sh
cargo test --locked --release -p kafes-core --lib measure_surface_conversion -- --ignored --nocapture
```

This times only the in-place RGBA to premultiplied BGRA conversion, not a network round trip
or display latency. It checks the output pixels and reports p50, p95 and p99 over 100 conversions
after five warmups per case. Compare the mock host's translucent border with both opaque and
fully translucent windows at the same resolution. Input restoration is outside the timer.
