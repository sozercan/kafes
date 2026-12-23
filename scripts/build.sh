#!/bin/sh
# Builds build/Kafes.app: the Rust core as a static library, then the Swift app around it.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

identity=$(scripts/signing-identity.sh)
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

# Tailcat supports Entra on macOS 14+. Ship MSAL with it unless Safari is
# selected, but only activate the broker for a signed Kafes registration.
# Dock helpers stay standalone.
bundle=$(plutil -extract CFBundleIdentifier raw app/Info.plist)
redirect=$(plutil -extract KafesEntraRedirectURI raw app/Info.plist 2>/dev/null || true)
mode=$(plutil -extract KafesEntraBroker raw app/Info.plist 2>/dev/null || true)
browser=$(plutil -extract KafesEntraBrowser raw app/Info.plist 2>/dev/null || true)
broker=${KAFES_ENTRA_BROKER:-$tailcat}
case "$browser" in
    safari|safari-native|safari-session) if [ -z "${KAFES_ENTRA_BROKER:-}" ]; then broker=0; fi ;;
esac
if [ "$mode" = true ] || { [ -z "$mode" ] && [ "$browser" != safari ] && [ "$browser" != safari-native ] && [ "$browser" != safari-session ] && [ "$redirect" = "msauth.$bundle://auth" ]; }; then
    broker=1
fi
# Shortcuts reads the actions from a file that Xcode derives from these constants.
values="$root/app/.build/Kafes.swiftconstvalues"
mkdir -p app/.build
printf '%s' '["AppIntent","AppEntity","EntityQuery","AppShortcutsProvider"]' > app/.build/intent-protocols.json
build_plain() {
    KAFES_ENTRA_BROKER=0 KAFES_CORE_LIB_DIR="$1" swift build --package-path app -c release \
        -Xswiftc -emit-const-values-path -Xswiftc "$values" \
        -Xswiftc -Xfrontend -Xswiftc -const-gather-protocols-file \
        -Xswiftc -Xfrontend -Xswiftc "$root/app/.build/intent-protocols.json"
}

# Every Dock app carries its own executable and never opens a session, so link that one
# against functions that trap instead of the Rust core, which is most of its size.
stub="$root/app/.build/dock-core"
mkdir -p "$stub"
grep -oE 'kafes_[a-z0-9_]+\(' crates/kafes-core/include/kafes.h | sort -u |
    sed 's/($/(void) { __builtin_trap(); }/; s/^/void /' > "$stub/kafes_core.c"
xcrun clang -c -mmacosx-version-min=13.0 "$stub/kafes_core.c" -o "$stub/kafes_core.o"
xcrun libtool -static -o "$stub/libkafes_core.a" "$stub/kafes_core.o"
build_plain "$stub"
bin=$(KAFES_ENTRA_BROKER=0 swift build --package-path app -c release --show-bin-path)
# Moved, so that nobody runs this one as Kafes.
mv "$bin/Kafes" "$stub/KafesDock"

if [ "$broker" != 1 ]; then
    # The same objects, linked again.
    build_plain "${KAFES_CORE_LIB_DIR:-$root/target/release}"
else
    KAFES_ENTRA_BROKER=1 swift build --package-path app --scratch-path app/.build/broker -c release
    bin=$(KAFES_ENTRA_BROKER=1 swift build --package-path app --scratch-path app/.build/broker -c release --show-bin-path)
fi

app=build/Kafes.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/Kafes" "$app/Contents/MacOS/Kafes"
cp app/Info.plist "$app/Contents/Info.plist"
cp app/Resources/Kafes.icns "$app/Contents/Resources/"
# A Windows program is no code to macOS, so the app's signature covers it as a resource.
scripts/build-windows.sh kafes-helper KafesHelper build/helper
cp build/helper/KafesHelper.exe "$app/Contents/Resources/"
if processor=$(xcrun --find appintentsmetadataprocessor 2>/dev/null); then
    printf '%s\n' "$root"/app/Sources/Kafes/*.swift > app/.build/intent-sources
    printf '%s\n' "$values" > app/.build/intent-values
    minimum=$(plutil -extract LSMinimumSystemVersion raw app/Info.plist)
    # Older versions of Xcode insist on the executable.
    "$processor" --force --compile-time-extraction --binary-file "$app/Contents/MacOS/Kafes" \
        --module-name Kafes --bundle-identifier "$bundle" \
        --toolchain-dir "${processor%/usr/bin/*}" --sdk-root "$(xcrun --show-sdk-path)" \
        --xcode-version "$(xcodebuild -version | awk '/^Build version/ { print $3 }')" \
        --platform-family macOS --deployment-target "$minimum" \
        --target-triple "$(uname -m)-apple-macosx$minimum" \
        --source-file-list app/.build/intent-sources \
        --swift-const-vals-list app/.build/intent-values \
        --output "$app/Contents/Resources"
else
    echo "Building without Shortcuts actions, which need Xcode."
fi
# Dock apps run a copy of this executable. Signed on its own it stays valid in their
# bundles; the main executable's signature covers the Info.plist of Kafes.app.
mkdir -p "$app/Contents/Helpers"
cp "$stub/KafesDock" "$app/Contents/Helpers/KafesDock"
codesign --force --timestamp=none --sign "$identity" "$app/Contents/Helpers/KafesDock"
if [ "$tailcat" = 1 ]; then
    if [ "${KAFES_TAILCAT_PREBUILT:-}" != true ]; then
        scripts/build-tailcat.sh
    fi
    cp build/tailcat/KafesTailcat "$app/Contents/Helpers/"
    cp build/tailcat/LICENSE "$app/Contents/Resources/Tailcat-LICENSE"
    codesign --force --timestamp=none --sign "$identity" "$app/Contents/Helpers/KafesTailcat"
else
    echo "Building without Tailcat. Set KAFES_TAILCAT=1 to require it."
fi
if [ "$broker" = 1 ]; then
    mkdir -p "$app/Contents/Frameworks"
    ditto "$bin/MSAL.framework" "$app/Contents/Frameworks/MSAL.framework"
    cp broker/MSAL-LICENSE "$app/Contents/Resources/"
    plutil -replace LSMinimumSystemVersion -string 14.0 "$app/Contents/Info.plist"
    scripts/sign-entra.sh "$app" app/Kafes.entitlements
else
    codesign --force --timestamp=none --sign "$identity" --entitlements app/Kafes.entitlements "$app"
    codesign --verify --deep --strict "$app"
fi
echo "Built $root/$app"
