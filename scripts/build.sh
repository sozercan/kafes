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
# Ad-hoc signature: enough to run on this Mac. Distribution needs a Developer ID.
codesign --force --sign - --entitlements app/Kafes.entitlements "$app"
echo "Built $root/$app"
