#!/bin/sh
# Measures typing and scrolling over a slow network: scripts/bench-network.sh <ssh host>
# The mock host runs in Docker on that Linux computer, once for each kind of network, and this Mac
# connects to all of them at the same time. The computer needs Debian or Ubuntu with cargo, rsync
# and Docker. Its own network settings stay as they are.
set -eu

remote=${1:?usage: scripts/bench-network.sh <ssh host>}
cd "$(dirname "$0")/.."
address=$(ssh -G "$remote" | awk '$1 == "hostname" { print $2 }')
run=kafes-bench-$$
logs=$(mktemp -d)
trap 'ssh "$remote" "docker ps -aq --filter name=$run | xargs -r docker rm -f" > /dev/null; rm -rf "$logs"' EXIT
trap 'exit 1' INT TERM

# The two builds are on different computers, so neither slows the other down.
ssh "$remote" 'mkdir -p .cache/kafes-bench'
rsync -a --delete --exclude target Cargo.toml Cargo.lock rust-toolchain.toml crates "$remote:.cache/kafes-bench/"
ssh "$remote" sh -s > "$logs/build" 2>&1 <<'REMOTE' &
set -eu
cd .cache/kafes-bench
PATH=$HOME/.cargo/bin:$PATH cargo build --locked --release -p kafes-mockhost
. /etc/os-release
docker build -t kafes-bench - <<DOCKERFILE
FROM $ID:$VERSION_ID
RUN apt-get update && apt-get install -y iproute2 ethtool
DOCKERFILE
REMOTE
build=$!
cargo test --locked --release -p kafes-mockhost --test session --no-run
wait "$build" || { cat "$logs/build"; exit 1; }

measure() { # <port> <name> <netem options>
    ssh "$remote" sh -s "$run-$1" "$1" "$3" > "$logs/$1" 2>&1 <<'REMOTE' || { cat "$logs/$1"; return 1; }
set -eu
name=$1 port=$2
shift 2
# SSH splits its arguments at each space.
netem=$*
# The mock host lets everyone in, so listen only on the address that SSH came in on.
set -- $SSH_CONNECTION
# Send packets one by one. Otherwise losing one can take 64 KB with it.
docker run -d --name "$name" --cap-add NET_ADMIN \
    -p "$3:$port:1000" -p "$3:$((port + 1)):1001" \
    -v "$HOME/.cache/kafes-bench/target/release/kafes-mockhost:/mockhost:ro" kafes-bench sh -ec "
        ethtool -K eth0 tso off gso off
        tc qdisc add dev eth0 root netem limit 10000 $netem
        /mockhost 0.0.0.0:1000 &
        KAFES_MOCK_GFX=1 KAFES_BENCH_ALPHA=opaque exec /mockhost 0.0.0.0:1001"
for _ in $(seq 50); do
    [ "$(docker logs "$name" 2>&1 | grep -c listening)" = 2 ] && exit
    sleep 0.1
done
docker logs "$name"
exit 1
REMOTE
    KAFES_BENCH_TYPING=$address:$1 KAFES_BENCH_SCROLLING=$address:$(($1 + 1)) \
        cargo test --locked --release -p kafes-mockhost --test session -- \
        --ignored --nocapture measure_ > "$logs/$1" 2>&1 || { cat "$logs/$1"; return 1; }
    sed -n "s/^NETWORK/$2:/p" "$logs/$1"
}

echo "Without the delays below, a packet to $address and back takes:"
ping -c 10 -i 0.2 -q "$address" | tail -1
# Delay and loss are for what the PC sends. A round trip gets longer by the whole delay.
measure 34100 'as it is' 'delay 0ms' & a=$!
measure 34110 '1.5% loss' 'loss 1.5%' & b=$!
measure 34120 '+50 ms' 'delay 50ms' & c=$!
measure 34130 '+200 ms' 'delay 200ms' & d=$!
measure 34140 '+200 ms, 1.5% loss' 'delay 200ms loss 1.5%' & e=$!
status=0
for job in $a $b $c $d $e; do wait "$job" || status=1; done
exit $status
