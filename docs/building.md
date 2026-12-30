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

### Measure RemoteApp redraw and resize on a Mac

Run from the repository root with a logged-in desktop. The test opens a local mock window.
Use a fresh Swift build directory for each revision so the test links the rebuilt Rust core.

```sh
(
    set -e
    cargo build --locked --release -p kafes-core -p kafes-mockhost
    scratch=$(mktemp -d)
    for alpha in opaque border dense; do
        KAFES_BENCH_ALPHA=$alpha swift test --package-path app --scratch-path "$scratch" \
            -c release --filter MockHostTests/testGraphicsRedrawBenchmark
    done
)
```

Without `KAFES_BENCH_ALPHA` the test skips. It enables per-window graphics and prints `BENCH`
samples in milliseconds from one resize or wheel request to the local surface write. A wheel
request shifts a gradient and sends all pixels, not a scroll command. Resizes alternate between
the listed width and 64 pixels narrower. Each case discards two warmups and checks edge and
interior pixels. The test does not measure display presentation or dropped frames.

### Measure typing and scrolling over a slow network

`scripts/bench-network.sh <ssh host>` runs the mock host in Docker on a Linux computer that you reach
with SSH, and connects this Mac to it over five kinds of network at the same time. That computer needs
Debian or Ubuntu with cargo, rsync and Docker. Use one on a private network that this Mac reaches
without a jump host, as the mock host lets everyone in while it runs. The delay and the packet loss stay inside the containers. It takes about a
minute after the first build. Don't build anything meanwhile.

- **Typing** presses a key ten times a second and prints how much later each one shows.
- **Scrolling** redraws a small window ten times a second, 96 KB each time, and prints how many
  pictures arrive and the longest time without one.
- **PC reports** is the round trip that the Start menu would show.

The times end when the pictures reach the core, before the Mac draws them. The mock host sends pixels
that are not compressed, and Linux decides how fast to send, so use the results to compare versions of
Kafes and kinds of network, not to predict what Windows does. Only packets from the PC get delayed or
lost.

To measure without a network, run the same tests against a mock host on this Mac:

```sh
KAFES_BENCH_ALPHA=opaque cargo test --locked --release -p kafes-mockhost --test session -- \
    --ignored --nocapture measure_
```

### Real Windows timing in CI

In the Mac `test` job, the existing Notepad integration test prints `Real Windows:` with two
elapsed times: starting the session through Tailcat until Notepad is active with a canvas,
and sending text until the test observes at least 200 changed pixels. These include the test
receiver's work. The first canvas can contain the desktop background, and the next repaint
can include other changes. Neither timing measures display latency or proves a keystroke
caused the repaint. At the end the test prints the round trip that Windows reports, as in the
Start menu. Use these to investigate slow runs, not as pass/fail thresholds.
