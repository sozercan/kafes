#!/bin/sh
# Builds build/setup/KafesHelperSetup.exe, which people run on the PC to reach it through Tailcat.
# It contains the Tailcat server that Tailscale publishes for Windows.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
out="$root/build/setup"
version=0.8.0
name=tailcat_${version}_windows_amd64
mkdir -p "$out"
if [ ! -f "$out/$name.gz" ]; then
    curl --fail --silent --show-error --location --retry 3 --output "$out/$name.zip" \
        "https://github.com/tailscale/tailcat/releases/download/v$version/$name.zip"
    echo "55d8c33f474fb2ecac31bc433ab9d713844e2bf80605737b1de9448ada747243  $out/$name.zip" |
        shasum -a 256 --check --quiet
    unzip -p "$out/$name.zip" tailcat.exe > "$out/tailcat.exe"
    gzip -9nc "$out/tailcat.exe" > "$out/$name.tmp"
    mv "$out/$name.tmp" "$out/$name.gz"
    rm "$out/$name.zip" "$out/tailcat.exe"
fi
KAFES_TAILCAT_SERVER="$out/$name.gz" scripts/build-windows.sh kafes-setup KafesHelperSetup "$out"
