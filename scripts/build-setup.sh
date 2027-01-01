#!/bin/sh
# Builds build/setup/KafesHelper.exe, which does on the PC what Remote Desktop cannot, and
# build/setup/KafesHelperSetup.exe, which people run on the PC to reach it through Tailcat. That
# one installs the other too.
# It contains the Tailcat server that Tailscale publishes for Windows. Microsoft Defender takes
# version 0.8.0 for a trojan and removes it.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
out="$root/build/setup"
version=0.6.0
name=tailcat_${version}_windows_amd64
mkdir -p "$out"
if [ ! -f "$out/$name.gz" ]; then
    curl --fail --silent --show-error --location --retry 3 --output "$out/$name.zip" \
        "https://github.com/tailscale/tailcat/releases/download/v$version/$name.zip"
    echo "649781e178b070a7a0635bb57408f540a1da36e224042e2cb48a6058dd7b9160  $out/$name.zip" |
        shasum -a 256 --check --quiet
    unzip -p "$out/$name.zip" tailcat.exe > "$out/tailcat.exe"
    gzip -9nc "$out/tailcat.exe" > "$out/$name.tmp"
    mv "$out/$name.tmp" "$out/$name.gz"
    rm "$out/$name.zip" "$out/tailcat.exe"
fi
scripts/build-windows.sh kafes-helper KafesHelper "$out"
# Windows does not come with the libraries of the compiler.
for library in unwind gcc winpthread; do
    if LC_ALL=C grep -aqiE "lib${library}[a-z0-9_.+-]*\.dll" "$out/KafesHelper.exe"; then
        echo "KafesHelper.exe needs a library that Windows does not have: $library" >&2
        exit 1
    fi
done
KAFES_HELPER="$out/KafesHelper.exe" KAFES_TAILCAT_SERVER="$out/$name.gz" scripts/build-windows.sh kafes-setup KafesHelperSetup "$out"
