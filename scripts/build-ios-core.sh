#!/bin/sh
# Builds the Rust core and Tailcat for the iOS app. Xcode runs this before it links the app.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

case ${PLATFORM_NAME:-iphonesimulator} in
    iphoneos) target=aarch64-apple-ios ;;
    iphonesimulator) target=aarch64-apple-ios-sim ;;
    *) echo "error: Kafes does not build for $PLATFORM_NAME" >&2; exit 1 ;;
esac

# Xcode does not look where rustup and Homebrew install, and exports settings for the app
# that would also reach the build scripts, which run on the Mac. Cargo can have another target
# folder in its settings, but the project links what is in this one.
clean() {
    env -i HOME="$HOME" PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH" TMPDIR="${TMPDIR:-/tmp}" \
        CARGO_TARGET_DIR="$root/target" \
        ${DEVELOPER_DIR:+DEVELOPER_DIR="$DEVELOPER_DIR"} "$@"
}
clean rustup target add "$target"
# Always optimized: a debug build of the graphics decoders is too slow to use.
clean cargo build --release --locked -p kafes-core --lib --target "$target"

# The program that tells of the notifications of Windows apps, which Kafes runs on the PC.
clean scripts/build-windows.sh kafes-helper KafesHelper build/helper
if [ -n "${TARGET_BUILD_DIR:-}" ]; then
    mkdir -p "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
    cp build/helper/KafesHelper.exe "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/"
fi

if clean sh -c 'command -v go' > /dev/null; then
    clean scripts/build-tailcat.sh "${PLATFORM_NAME:-iphonesimulator}"
else
    echo "warning: Building without Tailcat, which needs Go."
fi
