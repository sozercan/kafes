#!/bin/sh
# Build only the arm64 macOS slice. Upstream's XCFramework also builds iOS
# and Intel slices and is not distributed as a SwiftPM binary.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/build/tailcat"
mkdir -p "$out/include"
cd "$out"
go mod download -json github.com/tailscale/tailcat@v0.8.0 > module.json
test "$(plutil -extract Sum raw module.json)" = 'h1:GQbVaowfKqUFGteXbZuuDYRFB4SINAw1IJgrmoQj5/Y='
cd "$(plutil -extract Dir raw module.json)"
cp -f cmd/libtailcat/tailcat.h swift/include/module.modulemap "$out/include/"
cp -f LICENSE "$out/LICENSE"
MACOSX_DEPLOYMENT_TARGET=14.0 CGO_ENABLED=1 GOOS=darwin GOARCH=arm64 \
    CGO_CFLAGS="-mmacos-version-min=14.0" CGO_LDFLAGS="-mmacos-version-min=14.0" \
    go build -mod=readonly -buildmode=c-archive -tags "$(cat build-tags.txt)" \
    -ldflags "-s -w" -o "$out/libtailcat.a" ./cmd/libtailcat

set -- -target arm64-apple-macosx14.0 -swift-version 6 -O -I "$out/include"
swiftc "$@" -whole-module-optimization -parse-as-library -emit-module -emit-library -static \
    -module-name TailcatKit -emit-module-path "$out/TailcatKit.swiftmodule" \
    -o "$out/libTailcatKit.a" swift/Sources/TailcatKit/*.swift
swiftc "$@" -I "$out" "$root/tailcat/main.swift" "$out/libTailcatKit.a" "$out/libtailcat.a" \
    -framework CoreFoundation -framework Security -lresolv -o "$out/KafesTailcat"
