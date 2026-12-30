#!/bin/sh
# Builds the server for the tests, build/tailcat/server: an older one than the client, as a PC
# can have. With TS_DEBUG_TAILCAT_LOCAL_DERP=1 it brings a relay on this Mac, so that the tests
# need no Windows PC, account or network.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/build/tailcat"
mkdir -p "$out"
cd "$root"
stamp=$(cksum < scripts/build-tailcat-server.sh)
if [ -x "$out/server" ] && [ "$(cat "$out/server.stamp" 2>/dev/null)" = "$stamp" ]; then exit 0; fi
go mod download -json github.com/tailscale/tailcat@v0.6.0 > "$out/server.json"
test "$(plutil -extract Sum raw "$out/server.json")" = 'h1:q81gzzZpmitF9D87GHDqb36nLXSmwYO5gm/97+b2xMM='
cd "$(plutil -extract Dir raw "$out/server.json")"
go build -mod=readonly -tags "$(cat build-tags.txt)" -o "$out/server" ./cmd/tailcat
echo "$stamp" > "$out/server.stamp"
