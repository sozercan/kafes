#!/bin/sh
# Builds build/Kafes.app: the Rust core as a static library, then the Swift app around it.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

cargo build --release --locked -p kafes-core
swift build --package-path app -c release

app=build/Kafes.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$(swift build --package-path app -c release --show-bin-path)/Kafes" "$app/Contents/MacOS/Kafes"
cp app/Info.plist "$app/Contents/Info.plist"
cp app/Resources/Kafes.icns "$app/Contents/Resources/"
cp windows/entra.ps1 "$app/Contents/Resources/"
tailcat=${KAFES_TAILCAT:-auto}
if [ "$tailcat" = auto ]; then
    tailcat=0
    if [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] && \
        swiftc -version | grep -q 'Swift version 6' && command -v go >/dev/null && \
        go env GOVERSION | awk -F. '/^go1\./ { ok = $2 > 27 || ($2 == 27 && $3 + 0 >= 4) } END { exit !ok }'; then
        tailcat=1
    fi
fi
if [ "$tailcat" = 1 ]; then
    scripts/build-tailcat.sh
    mkdir -p "$app/Contents/Helpers"
    cp build/tailcat/KafesTailcat "$app/Contents/Helpers/"
    cp build/tailcat/LICENSE "$app/Contents/Resources/Tailcat-LICENSE"
    codesign --force --sign - "$app/Contents/Helpers/KafesTailcat"
else
    echo "Building without Tailcat. Set KAFES_TAILCAT=1 to require it."
fi
# Ad-hoc signature: enough to run on this Mac. Distribution needs a Developer ID.
codesign --force --sign - "$app"
echo "Built $root/$app"
