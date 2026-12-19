#!/bin/sh
# Build the isolated MSAL check with Kafes's bundle identity and unchanged
# registration settings. This does not replace the main Kafes.app.
set -eu
cd "$(dirname "$0")/.."
swift build -c release --package-path broker
bin=$(swift build -c release --package-path broker --show-bin-path)
out=build/broker
mkdir -p "$out"
tmp=$(mktemp -d "$out/.stage.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
app="$tmp/KafesBroker.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Frameworks" "$contents/Resources"
cp "$bin/KafesBroker" "$contents/MacOS/"
ditto "$bin/MSAL.framework" "$contents/Frameworks/MSAL.framework"
cp broker/MSAL-LICENSE "$contents/Resources/"
cp app/Resources/Kafes.icns "$contents/Resources/"
cp app/Info.plist "$contents/Info.plist"
plutil -replace CFBundleExecutable -string KafesBroker "$contents/Info.plist"
plutil -replace CFBundleName -string 'Kafes Broker Check' "$contents/Info.plist"
plutil -replace LSMinimumSystemVersion -string 14.0 "$contents/Info.plist"
plutil -insert LSUIElement -bool true "$contents/Info.plist"

scripts/sign-entra.sh "$app"
rm -rf "$out/KafesBroker.app"
mv "$app" "$out/"
echo "Built $PWD/$out/KafesBroker.app"
