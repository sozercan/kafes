#!/bin/sh
# Use a 0.6.0 server with its embedded local relay. No Windows PC or account required.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
test -x build/Kafes.app/Contents/Helpers/KafesTailcat || {
    echo "Build the app first with KAFES_TAILCAT=1 scripts/build.sh" >&2
    exit 1
}
out="$root/build/tailcat"
mkdir -p "$out"
go mod download -json github.com/tailscale/tailcat@v0.6.0 > "$out/server.json"
test "$(plutil -extract Sum raw "$out/server.json")" = 'h1:q81gzzZpmitF9D87GHDqb36nLXSmwYO5gm/97+b2xMM='
(
    cd "$(plutil -extract Dir raw "$out/server.json")"
    go build -mod=readonly -tags "$(cat build-tags.txt)" -o "$out/server" ./cmd/tailcat
)
KAFES_TEST_TAILCAT="$out/server" cargo test --locked -p kafes-mockhost --test session tailcat_reconnect -- --ignored
