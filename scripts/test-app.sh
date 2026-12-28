#!/bin/bash
# Link the app tests against a native core from this checkout, without packaging.
set -euo pipefail
unset CDPATH
for arg in "$@"; do
    case "$arg" in
        --skip-build|--skip-build=*)
            echo "Cannot use --skip-build because the test bundle must link the current core." >&2
            exit 2
            ;;
    esac
done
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
    END { if (!ran) exit 3 }
' || {
    codes=("${PIPESTATUS[@]}")
    if (( codes[0] != 0 )); then
        exit "${codes[0]}"
    fi
    if (( codes[1] == 3 )); then
        echo "No XCTest cases ran." >&2
        exit 1
    fi
    exit "${codes[1]}"
}
