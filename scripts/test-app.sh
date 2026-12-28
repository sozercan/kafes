#!/bin/bash
# Link the app tests against a native core from this checkout, without packaging.
set -euo pipefail
# Let rustup select the checkout's rust-toolchain.toml.
unset CDPATH RUSTUP_TOOLCHAIN
# A help flag inside a test command can be a compiler argument, e.g. -Xswiftc -help.
if (( $# == 1 )); then
    case "$1" in
        -h|-help|--help|--help-hidden)
            echo 'scripts/test-app.sh [--filter TestClass] [swift test options]'
            echo 'Builds the native Rust core and mock host, then runs the Kafes app tests.'
            echo
            exec swift test "$1"
            ;;
        --version) exec swift test "$1" ;;
    esac
fi
parallel=false
show_coverage_path=false
discovery=false
forwarded=false
position=0
for arg in "$@"; do
    ((position += 1))
    # SwiftPM passes the argument after -Xswiftc, -Xcc, etc. to another tool.
    if $forwarded; then
        forwarded=false
        continue
    fi
    flag=${arg%%=*}
    case "$flag" in
        -X*)
            if [[ $arg != *=* ]]; then forwarded=true; fi
            ;;
        -l|--list-tests) discovery=true ;;
        list|last)
            # After options, "list" could be a value (e.g. --filter list).
            # Ask SwiftPM which command owns this prefix without running it.
            if (( position == 1 )) || swift test "${@:1:position}" --help 2>/dev/null |
                grep -E "^USAGE: swift test $flag( |$)" >/dev/null; then
                discovery=true
            fi
            ;;
        --parallel) parallel=true ;;
        --show-codecov-path|--show-code-coverage-path|--show-coverage-path)
            show_coverage_path=true
            ;;
        --package-path)
            echo "Cannot override --package-path because this script tests the Kafes app." >&2
            exit 2
            ;;
        --triple|--arch|--destination|--swift-sdk|--experimental-swift-sdk)
            echo "Remove $flag. App tests use the native macOS target for both Rust and Swift." >&2
            exit 2
            ;;
        --skip-build)
            echo "Cannot use --skip-build because the test bundle must link the current core." >&2
            exit 2
            ;;
    esac
done
cd "$(dirname "$0")/.."
# SwiftPM can dispatch "list" and build tests even with a coverage flag.
if $show_coverage_path && ! $discovery; then
    exec swift test --package-path app "$@"
fi
# Cargo releases its lock before SwiftPM links the core or XCTest starts the host.
target_dir=target
if [[ -n ${CARGO_TARGET_DIR:-} ]]; then
    checkout=$(pwd -P | shasum -a 256 | cut -d ' ' -f 1)
    target_dir="$CARGO_TARGET_DIR/kafes-test-$checkout"
fi
host=$(rustc -vV | sed -n 's/^host: //p')
# Under Rosetta the shell and the two compilers can report different architectures.
swift_host=$(swift -print-target-info | plutil -extract target.unversionedTriple raw -o - -)
case "$host/$swift_host" in
    aarch64-apple-darwin/arm64-apple-macosx|x86_64-apple-darwin/x86_64-apple-macosx) ;;
    *)
        echo "Rust target $host and Swift target $swift_host must use the same macOS architecture." >&2
        exit 2
        ;;
esac
CARGO_BUILD_BUILD_DIR="$target_dir" cargo build --locked -p kafes-core -p kafes-mockhost \
    --target "$host" --target-dir "$target_dir"
KAFES_CORE_LIB_DIR=$(cd "$target_dir/$host/debug" && pwd)
export KAFES_CORE_LIB_DIR
export KAFES_MOCKHOST="$KAFES_CORE_LIB_DIR/kafes-mockhost"

# XCTest inherits the launch architecture.
swift_test=(arch "-${swift_host%%-*}" swift test --package-path app)
if $discovery; then
    # Listing tests and displaying previous results do not execute test cases.
    exec "${swift_test[@]}" "$@"
fi
if $parallel; then
    # SwiftPM hides per-worker XCTest summaries unless verbose.
    set -- --verbose "$@"
fi
# XCTest includes skipped cases in its count.
"${swift_test[@]}" "$@" 2>&1 | awk '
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
