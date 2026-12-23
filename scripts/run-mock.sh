#!/bin/sh
# Runs Kafes against the mock host, a fake Windows PC with toy windows. No Windows needed.
# KAFES_MOCK_GFX=1 sends each window as its own graphics surface instead of desktop bitmaps.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
port=${KAFES_MOCK_PORT:-3390}

[ -x build/Kafes.app/Contents/MacOS/Kafes ] || scripts/build.sh
cargo build --release --locked -p kafes-mockhost
target/release/kafes-mockhost "$port" &
mock=$!
trap 'kill "$mock" 2>/dev/null || true' EXIT INT TERM
sleep 1
# Returns when Kafes quits (⌥⌘Q).
open -W -n build/Kafes.app --env KAFES_MOCK_HOST="127.0.0.1:$port" --env KAFES_LOG="${KAFES_LOG:-warn}"
