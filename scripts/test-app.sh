#!/bin/bash
# Link the app tests against a native core from this checkout, without packaging.
set -euo pipefail
# Let rustup select the checkout's rust-toolchain.toml.
unset CDPATH RUSTUP_TOOLCHAIN
for arg in "$@"; do
    case "$arg" in
        --parallel)
            # SwiftPM hides per-worker XCTest summaries unless verbose.
            set -- --verbose "$@"
            ;;
        --package-path|--package-path=*)
            echo "Cannot override --package-path because this script tests the Kafes app." >&2
            exit 2
            ;;
        --triple|--triple=*|--arch|--arch=*)
            echo "Remove ${arg%%=*}. App tests use the host architecture for both Rust and Swift." >&2
            exit 2
            ;;
        --skip-build|--skip-build=*)
            echo "Cannot use --skip-build because the test bundle must link the current core." >&2
            exit 2
            ;;
    esac
done
cd "$(dirname "$0")/.."
# Cargo releases its lock before SwiftPM links the core or XCTest starts the host.
target_dir=target
if [[ -n ${CARGO_TARGET_DIR:-} ]]; then
    checkout=$(pwd -P | shasum -a 256 | cut -d ' ' -f 1)
    target_dir="$CARGO_TARGET_DIR/kafes-test-$checkout"
fi
host=$(rustc -vV | sed -n 's/^host: //p')
CARGO_BUILD_BUILD_DIR="$target_dir" cargo build --locked -p kafes-core -p kafes-mockhost \
    --target "$host" --target-dir "$target_dir"
KAFES_CORE_LIB_DIR=$(cd "$target_dir/$host/debug" && pwd)
export KAFES_CORE_LIB_DIR
export KAFES_MOCKHOST="$KAFES_CORE_LIB_DIR/kafes-mockhost"

# XCTest includes skipped cases in the executed count.
swift test --package-path app "$@" 2>&1 | awk '
    { print; fflush() }
    $1 == "Executed" && $2 ~ /^[1-9][0-9]*$/ && $3 ~ /^tests?,$/ && ($7 != "skipped" || $2 > $5) { ran = 1 }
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
