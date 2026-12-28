#!/bin/bash
# Link the app tests against a native core from this checkout, without packaging.
set -euo pipefail
cd "$(dirname "$0")/.."
target_dir=${CARGO_TARGET_DIR:-target}
host=$(rustc -vV | sed -n 's/^host: //p')
cargo build --locked -p kafes-core --target "$host" --target-dir "$target_dir"
KAFES_CORE_LIB_DIR=$(cd "$target_dir/$host/debug" && pwd)
export KAFES_CORE_LIB_DIR

# SwiftPM exits successfully even when a filter matched nothing.
swift test --package-path app "$@" 2>&1 | awk '
    { print; fflush() }
    /Executed [1-9][0-9]* tests?,/ { ran = 1 }
    /^\[[1-9][0-9]*\/[1-9][0-9]*\] Testing / { ran = 1 }
    END { if (!ran) { print "No XCTest cases ran." > "/dev/stderr"; exit 1 } }
'
