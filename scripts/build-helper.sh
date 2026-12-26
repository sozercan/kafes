#!/bin/sh
# Builds build/helper/KafesHelper.exe, which Kafes runs on the PC. Rust's own linker makes
# Windows programs on a Mac, and Rust publishes the import libraries that rustup leaves out.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
out="$root/build/helper"
target=x86_64-pc-windows-gnullvm
rust=1.94.1
name=rust-mingw-$rust-$target
libraries="$out/$name/rust-mingw/lib/rustlib/$target/lib/self-contained"
mkdir -p "$out"
if [ ! -d "$libraries" ]; then
    curl --fail --silent --show-error --location --retry 3 \
        --output "$out/$name.tar.xz" "https://static.rust-lang.org/dist/$name.tar.xz"
    echo "301af373b7d926db57f7229af7a09f60e7371da595bc8c2775aa7f29bdd0abaf  $out/$name.tar.xz" |
        shasum -a 256 --check --quiet
    tar -xf "$out/$name.tar.xz" -C "$out"
    rm "$out/$name.tar.xz"
fi
host=$(rustc -vV | sed -n 's/^host: //p')
# Separated by a byte that no path has. The program has no use for the paths of this Mac.
flags=$(printf '%s\037' -L "native=$libraries" -C link-self-contained=yes \
    -C target-feature=+crt-static "--remap-path-prefix=$HOME=" "--remap-path-prefix=$root=")
CARGO_ENCODED_RUSTFLAGS=${flags%?} \
CARGO_TARGET_X86_64_PC_WINDOWS_GNULLVM_LINKER="$(rustc --print sysroot)/lib/rustlib/$host/bin/gcc-ld/ld.lld" \
    cargo build --profile helper --locked -p kafes-helper --target "$target"
cp "target/$target/helper/KafesHelper.exe" "$out/"
