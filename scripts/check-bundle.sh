#!/bin/bash
# Validate the ad hoc app produced by scripts/build.sh before the next build replaces it.
set -euo pipefail
cd "$(dirname "$0")/.."
app=build/Kafes.app
contents=$app/Contents
main=$contents/MacOS/Kafes
dock=$contents/Helpers/KafesDock
tailcat=$contents/Helpers/KafesTailcat
msal=$contents/Frameworks/MSAL.framework

case "${1:-}" in
    direct|safari) minimum=13.0 ;;
    broker) minimum=14.0 ;;
    *) echo "Usage: $0 direct|safari|broker" >&2; exit 2 ;;
esac

check_target() {
    echo "Checking $1 targets macOS $2"
    xcrun vtool -show-build "$1" | awk '$1 == "minos" { print $2 }' | grep -Fx "$2"
}

trap 'echo "Bundle check failed: $BASH_COMMAND" >&2' ERR
codesign --verify --deep --strict "$app"
codesign --display --entitlements - --xml "$app" | plutil -convert xml1 -o - - |
    diff -u <(plutil -convert xml1 -o - app/Kafes.entitlements) -
test "$(plutil -extract LSMinimumSystemVersion raw "$contents/Info.plist")" = "$minimum"
check_target "$main" "$minimum"

# Kafes sends this to the PC, and holds it in memory for that.
helper=$contents/Resources/KafesHelper.exe
file "$helper" | grep -F 'PE32+ executable' | grep -F x86-64
test "$(stat -f %z "$helper")" -lt 1000000
# Windows does not come with the libraries of the compiler.
if LC_ALL=C grep -aoiE 'lib(unwind|gcc|winpthread)[a-z0-9_.+-]*\.dll' "$helper"; then
    echo "$helper needs a library that Windows does not have" >&2
    exit 1
fi

# Shortcuts and Spotlight find the actions here.
intents=$contents/Resources/Metadata.appintents/extract.actionsdata
for action in ConnectToPC OpenWindowsApp; do
    test "$(plutil -extract "actions.$action.openAppWhenRun" raw "$intents")" = true
done
test "$(plutil -extract autoShortcuts raw "$intents")" = 2

if [[ $1 == direct ]]; then
    test ! -e "$tailcat"
else
    test -x "$tailcat"
    codesign --verify --strict "$tailcat"
    check_target "$tailcat" 14.0
fi

if [[ $1 == safari ]]; then
    test "$(plutil -extract KafesEntraBrowser raw "$contents/Info.plist")" = safari-session
fi

# Dock apps copy this executable, so every variant carries it, signed on its own.
test -x "$dock"
codesign --verify --strict "$dock"
check_target "$dock" 13.0
# The Rust core would make every Dock app about 30 MB.
test "$(stat -f %z "$dock")" -lt 8000000
standalone=("$dock")
if [[ $1 == broker ]]; then
    test -x "$msal/MSAL"
    otool -L "$main" | grep -F MSAL.framework/
else
    test ! -e "$msal"
    standalone+=("$main")
fi
for binary in "${standalone[@]}"; do
    links=$(otool -L "$binary")
    if [[ $links == *MSAL.framework/* ]]; then
        echo "$binary must run without MSAL" >&2
        exit 1
    fi
done
