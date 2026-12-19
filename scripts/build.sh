#!/bin/sh
# Builds build/Kafes.app: the Rust core as a static library, then the Swift app around it.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

cargo build --release --locked -p kafes-core
tailcat=${KAFES_TAILCAT:-auto}
if [ "$tailcat" = auto ]; then
    tailcat=0
    if [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] && \
        swiftc -version | grep -q 'Swift version 6' && command -v go >/dev/null && \
        go env GOVERSION | awk -F. '/^go1\./ { ok = $2 > 27 || ($2 == 27 && $3 + 0 >= 4) } END { exit !ok }'; then
        tailcat=1
    fi
fi

# Tailcat supports Entra on macOS 14+. Ship MSAL with it, but only activate
# the broker for a signed Kafes registration. Dock helpers stay standalone.
redirect=$(plutil -extract KafesEntraRedirectURI raw app/Info.plist 2>/dev/null || true)
broker=${KAFES_ENTRA_BROKER:-$tailcat}
if [ "$redirect" = "msauth.dev.kafes.Kafes://auth" ]; then
    broker=1
fi
KAFES_ENTRA_BROKER=0 swift build --package-path app -c release
plain=$(KAFES_ENTRA_BROKER=0 swift build --package-path app -c release --show-bin-path)
bin="$plain"
if [ "$broker" = 1 ]; then
    KAFES_ENTRA_BROKER=1 swift build --package-path app --scratch-path app/.build/broker -c release
    bin=$(KAFES_ENTRA_BROKER=1 swift build --package-path app --scratch-path app/.build/broker -c release --show-bin-path)
fi

app=build/Kafes.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/Kafes" "$app/Contents/MacOS/Kafes"
cp app/Info.plist "$app/Contents/Info.plist"
cp app/Resources/Kafes.icns "$app/Contents/Resources/"
if [ "$tailcat" = 1 ]; then
    scripts/build-tailcat.sh
    mkdir -p "$app/Contents/Helpers"
    cp build/tailcat/KafesTailcat "$app/Contents/Helpers/"
    cp build/tailcat/LICENSE "$app/Contents/Resources/Tailcat-LICENSE"
    codesign --force --sign - "$app/Contents/Helpers/KafesTailcat"
else
    echo "Building without Tailcat. Set KAFES_TAILCAT=1 to require it."
fi
if [ "$broker" = 1 ]; then
    mkdir -p "$app/Contents/Frameworks" "$app/Contents/Helpers"
    ditto "$bin/MSAL.framework" "$app/Contents/Frameworks/MSAL.framework"
    cp broker/MSAL-LICENSE "$app/Contents/Resources/"
    cp "$plain/Kafes" "$app/Contents/Helpers/KafesDock"
    codesign --force --sign - "$app/Contents/Helpers/KafesDock"
    plutil -replace LSMinimumSystemVersion -string 14.0 "$app/Contents/Info.plist"
    scripts/sign-entra.sh "$app" app/Kafes.entitlements
else
    codesign --force --sign - --entitlements app/Kafes.entitlements "$app"
fi
echo "Built $root/$app"
