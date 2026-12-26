#!/bin/sh
# Reconnects the Mac's helper through a real server to the mock host. No Windows PC or account
# required.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
test -x build/Kafes.app/Contents/Helpers/KafesTailcat || {
    echo "Build the app first with KAFES_TAILCAT=1 scripts/build.sh" >&2
    exit 1
}
scripts/build-tailcat-server.sh
KAFES_TEST_TAILCAT="$root/build/tailcat/server" \
    cargo test --locked -p kafes-mockhost --test session tailcat_reconnect -- --ignored
