#!/bin/sh
# Builds the Tailcat helper of the Mac app, or with "iphoneos" or "iphonesimulator" the library
# that the iOS app links. Upstream's XCFramework builds every slice at once and is not
# distributed as a SwiftPM binary.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
platform=${1:-macosx}
out="$root/build/tailcat"
[ "$platform" = macosx ] || out="$out-$platform"
mkdir -p "$out/include"
cd "$out"

# Xcode runs this for each build of the iOS app.
stamp="$(cksum < "$root/scripts/build-tailcat.sh") $(swiftc -version 2>/dev/null | head -1)"
if [ "$platform" != macosx ] && [ "$(cat stamp 2>/dev/null)" = "$stamp" ]; then exit 0; fi

go mod download -json github.com/tailscale/tailcat@v0.8.0 > module.json
test "$(plutil -extract Sum raw module.json)" = 'h1:GQbVaowfKqUFGteXbZuuDYRFB4SINAw1IJgrmoQj5/Y='
source=$(plutil -extract Dir raw module.json)
cd "$source"
cp -f cmd/libtailcat/tailcat.h swift/include/module.modulemap "$out/include/"
cp -f LICENSE "$out/LICENSE"
tags=$(cat build-tags.txt)
export CGO_ENABLED=1 GOARCH=arm64

MACOSX_DEPLOYMENT_TARGET=14.0
case $platform in
    macosx)
        export MACOSX_DEPLOYMENT_TARGET GOOS=darwin
        export CGO_CFLAGS="-mmacos-version-min=14.0" CGO_LDFLAGS="-mmacos-version-min=14.0"
        set -- -target arm64-apple-macosx14.0
        ;;
    iphoneos)
        # The module cache holds no executable files.
        export GOOS=ios CC="sh $source/swift/script/clangwrap-ios.sh"
        tags="ios,$tags"
        set -- -target arm64-apple-ios17.0 -sdk "$(xcrun --sdk iphoneos --show-sdk-path)"
        ;;
    iphonesimulator)
        export GOOS=ios CC="sh $source/swift/script/clangwrap-ios-sim-arm.sh"
        tags="ios,$tags"
        set -- -target arm64-apple-ios17.0-simulator -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)"
        ;;
    *) echo "Unknown platform $platform" >&2; exit 1 ;;
esac
go build -mod=readonly -buildmode=c-archive -tags "$tags" -ldflags "-s -w" -o "$out/libtailcat.a" ./cmd/libtailcat

if [ "$platform" != macosx ]; then
    # Whoever imports the module links what it needs, so the app also builds without it.
    chmod u+w "$out/include/module.modulemap"
    cat > "$out/include/module.modulemap" <<'MAP'
module CTailcat {
    header "tailcat.h"
    link "tailcat"
    link "resolv"
    link framework "CoreFoundation"
    link framework "Security"
    export *
}
MAP
fi

set -- "$@" -swift-version 6 -O -I "$out/include"
link=
[ "$platform" = macosx ] || link="-module-link-name TailcatKit"
# shellcheck disable=SC2086 # Two words or none.
swiftc "$@" -whole-module-optimization -parse-as-library -emit-module -emit-library -static \
    -module-name TailcatKit $link -emit-module-path "$out/TailcatKit.swiftmodule" \
    -o "$out/libTailcatKit.a" swift/Sources/TailcatKit/*.swift
if [ "$platform" != macosx ]; then
    echo "$stamp" > "$out/stamp"
    exit 0
fi
swiftc "$@" -I "$out" "$root/tailcat/main.swift" "$out/libTailcatKit.a" "$out/libtailcat.a" \
    -framework CoreFoundation -framework Security -lresolv -o "$out/KafesTailcat"
