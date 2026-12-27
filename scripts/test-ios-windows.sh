#!/bin/sh
# Uses Notepad on a real Windows PC through Tailcat, from the iOS app in a simulator, once
# scripts/test-ios.sh has built both: test-ios-windows.sh <host> <identity> [simulator name].
# <host> is the folder that .github/actions/windows-host makes, and <identity> the Tailcat key
# that the PC lets in. The result with a screenshot goes to build/ios/windows.xcresult.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
host=$1
identity=$2
device=${3:-iPad Pro 13-inch (M5)}
cd "$root"

TEST_RUNNER_KAFES_TEST_WINDOWS_HOST=$(cat "$host/name")
TEST_RUNNER_KAFES_TEST_WINDOWS_ADDRESS=$(cat "$host/address")
TEST_RUNNER_KAFES_TEST_WINDOWS_PASSWORD=$(cat "$host/password")
TEST_RUNNER_KAFES_TEST_WINDOWS_IDENTITY=$(cat "$identity")
export TEST_RUNNER_KAFES_TEST_WINDOWS_HOST TEST_RUNNER_KAFES_TEST_WINDOWS_ADDRESS
export TEST_RUNNER_KAFES_TEST_WINDOWS_PASSWORD TEST_RUNNER_KAFES_TEST_WINDOWS_IDENTITY

rm -rf build/ios/windows.xcresult
log=$(mktemp)
trap 'rm -f "$log" "$log.ok"' EXIT
test=testNotepadOnRealWindows
{ xcodebuild test-without-building -project ios/Kafes.xcodeproj -scheme Kafes \
    -destination "platform=iOS Simulator,name=$device" -derivedDataPath build/ios/derived \
    -resultBundlePath build/ios/windows.xcresult -only-testing:"KafesTests/ConnectionTests/$test" && touch "$log.ok"; } 2>&1 |
    tee "$log"
# A pipe ends like its last command. A test that was skipped or not found does not fail xcodebuild.
[ -e "$log.ok" ] && grep -q "$test\]' passed" "$log"
