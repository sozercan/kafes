#!/bin/sh
# Tests the iOS app in a simulator against mock hosts: test-ios.sh [simulator name].
# Results with screenshots go to build/ios/<simulator name>.xcresult.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
device=${1:-iPad Pro 13-inch (M5)}
port=${KAFES_MOCK_PORT:-3390}
graphics=$((port + 1))
keeping=$((port + 2))
result="build/ios/$device.xcresult"

# Optimized, or it takes half a minute to send the desktop of an iPad.
cargo build --release --locked -p kafes-mockhost
host=$(cargo metadata --locked --no-deps --format-version 1 | plutil -extract target_directory raw -)/release/kafes-mockhost
"$host" "$port" &
plain=$!
KAFES_MOCK_GFX=1 "$host" "$graphics" &
surfaces=$!
KAFES_MOCK_KEEP=1 "$host" "$keeping" &
keeper=$!
trap 'kill "$plain" "$surfaces" "$keeper" 2>/dev/null || true' EXIT INT TERM

rm -rf "$result"
mkdir -p build/ios
# xcodebuild hands these to the tests without the prefix.
export TEST_RUNNER_KAFES_TEST_HOST="127.0.0.1:$port"
export TEST_RUNNER_KAFES_TEST_GRAPHICS_HOST="127.0.0.1:$graphics"
export TEST_RUNNER_KAFES_TEST_KEEPING_HOST="127.0.0.1:$keeping"
# An app can fail to start while the simulator still does.
xcrun simctl bootstatus "$device" -b || echo "warning: Could not start $device ahead of the tests."
# The mock hosts take one session at a time.
xcodebuild test -project ios/Kafes.xcodeproj -scheme Kafes -destination "platform=iOS Simulator,name=$device" \
    -derivedDataPath build/ios/derived -resultBundlePath "$result" -parallel-testing-enabled NO
