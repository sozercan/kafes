#!/bin/sh
# Usage: build-windows.sh PACKAGE PROGRAM FOLDER
# Builds a program for the PC. Rust's own linker makes Windows programs on a Mac, and Rust
# publishes the import libraries that rustup leaves out.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
out="$root/build/windows"
target=x86_64-pc-windows-gnullvm
target_dir=${CARGO_TARGET_DIR:-target}
rust=1.94.1
name=rust-mingw-$rust-$target
libraries="$out/$name/rust-mingw/lib/rustlib/$target/lib/self-contained"
mkdir -p "$out" "$3"
if [ ! -d "$libraries" ]; then
    curl --fail --silent --show-error --location --retry 3 \
        --output "$out/$name.tar.xz" "https://static.rust-lang.org/dist/$name.tar.xz"
    echo "301af373b7d926db57f7229af7a09f60e7371da595bc8c2775aa7f29bdd0abaf  $out/$name.tar.xz" |
        shasum -a 256 --check --quiet
    tar -xf "$out/$name.tar.xz" -C "$out"
    rm "$out/$name.tar.xz"
fi
host=$(rustc -vV | sed -n 's/^host: //p')
# Separated by a byte that no path has. The program has no use for the paths of this Mac. It takes
# its DLLs only from System32 (0x800), and not from the folder that people downloaded it to.
flags=$(printf '%s\037' -L "native=$libraries" -C link-self-contained=yes \
    -C target-feature=+crt-static -C link-arg=--dependent-load-flag=0x800 "--remap-path-prefix=$HOME=" "--remap-path-prefix=$root=")
CARGO_ENCODED_RUSTFLAGS=${flags%?} \
CARGO_TARGET_X86_64_PC_WINDOWS_GNULLVM_LINKER="$(rustc --print sysroot)/lib/rustlib/$host/bin/gcc-ld/ld.lld" \
    cargo build --profile helper --locked -p "$1" --target "$target" --target-dir "$target_dir"
cp "$target_dir/$target/helper/$2.exe" "$3/"
