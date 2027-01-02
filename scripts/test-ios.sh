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

# Build everything before the simulator starts, which leaves little of a small Mac to compilers.
# Optimized, or it takes half a minute to send the desktop of an iPad.
cargo build --release --locked -p kafes-mockhost
if command -v go > /dev/null; then scripts/build-tailcat-server.sh; fi
xcodebuild build-for-testing -project ios/Kafes.xcodeproj -scheme Kafes \
    -destination "platform=iOS Simulator,name=$device" -derivedDataPath build/ios/derived
host=$(cargo metadata --locked --no-deps --format-version 1 | plutil -extract target_directory raw -)/release/kafes-mockhost
"$host" "$port" &
plain=$!
KAFES_MOCK_GFX=1 KAFES_BENCH_ALPHA=opaque "$host" "$graphics" &
surfaces=$!
KAFES_MOCK_KEEP=1 "$host" "$keeping" &
keeper=$!
tailcat=
keys=$(mktemp -d)
trap 'kill "$plain" "$surfaces" "$keeper" $tailcat 2>/dev/null || true; rm -rf "$keys"' EXIT INT TERM

rm -rf "$result"
mkdir -p build/ios
# xcodebuild hands these to the tests without the prefix.
export TEST_RUNNER_KAFES_TEST_HOST="127.0.0.1:$port"
export TEST_RUNNER_KAFES_TEST_GRAPHICS_HOST="127.0.0.1:$graphics"
export TEST_RUNNER_KAFES_TEST_KEEPING_HOST="127.0.0.1:$keeping"
# An app can fail to start while the simulator still does.
xcrun simctl bootstatus "$device" -b || echo "warning: Could not start $device ahead of the tests."

# A Tailcat server in front of the first mock host, which lets in only this key.
if command -v go > /dev/null; then
    server="$root/build/tailcat/server"
    "$server" genkey --client --key="$keys/client.private.json" > /dev/null
    key() { plutil -extract "$1" raw "$keys/client.private.json"; }
    TS_DEBUG_TAILCAT_LOCAL_DERP=1 "$server" --json serve --key=new --allow="$(key Public.ServerPublic)" "$port" \
        > "$keys/server" 2> "$keys/errors" &
    tailcat=$!
    tries=0
    until [ -s "$keys/server" ]; do
        tries=$((tries + 1))
        if [ "$tries" -gt 60 ] || ! kill -0 "$tailcat"; then
            echo "error: The Tailcat server did not start." >&2
            cat "$keys/errors" >&2
            exit 1
        fi
        sleep 0.5
    done
    TEST_RUNNER_KAFES_TEST_TAILCAT_ADDRESS=$(head -1 "$keys/server" | plutil -extract listenAddr raw -)
    TEST_RUNNER_KAFES_TEST_TAILCAT_IDENTITY=$(printf '{"private_key":"%s","public_key":"%s","preshared_key":"%s"}' \
        "$(key Private)" "$(key Public.ServerPublic)" "$(key Public.PresharedKey)")
    export TEST_RUNNER_KAFES_TEST_TAILCAT_ADDRESS TEST_RUNNER_KAFES_TEST_TAILCAT_IDENTITY
elif [ "${CI:-}" = true ]; then
    echo "error: The tests need Go for Tailcat." >&2
    exit 1
else
    echo "warning: Testing without Tailcat, which needs Go."
fi
# The mock hosts take one session at a time.
xcodebuild test-without-building -project ios/Kafes.xcodeproj -scheme Kafes -destination "platform=iOS Simulator,name=$device" \
    -derivedDataPath build/ios/derived -resultBundlePath "$result" -parallel-testing-enabled NO
