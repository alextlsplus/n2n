#!/bin/bash
# Functional tests for falling back to the supernode when a direct (P2P) path
# fails, in network namespaces (topology: ../failover-tests/netsetup.sh, one
# supernode on 10.98.0.1:7701, edges A 10.98.0.11 and B 10.98.0.12).
#
# usage: sudo run.sh <directory with edge and supernode>
#        sudo MEASURE_ONLY=1 run.sh <dir>   only report, assert nothing
# needs: iproute2, nftables (nft), python3, ping, bash
#
# The edges talk peer-to-peer; then the direct path between them breaks while
# both still reach the supernode:
#   both     A and B drop each other's packets (both directions lost)
#   one-way  only packets from B to A are lost
# Reported: the longest pause of a ping from A to B (5 per second), and, once
# the direct path works again, how long until A and B are peer-to-peer again.
# Then, with 10% random loss on the direct path and traffic in one direction
# only (A sends, B never answers), the edges must not give up the direct path.

set -u

BIN=$(cd "${1:?usage: run.sh <bin dir>}" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
NET="$HERE/../failover-tests/netsetup.sh"
PEERMODE="$HERE/../portmap-tests/peer_mode.py"
LOG=${TESTLOG_DIR:-/tmp/p2p-fallback-test-logs}
MEASURE_ONLY=${MEASURE_ONLY:-0}
mkdir -p "$LOG"

MAC_A=02:00:00:00:02:0A
MAC_B=02:00:00:00:02:0B
MAX_PAUSE=5          # seconds, longest pause of the ping after the break
MAX_BACK=60          # seconds, until peer-to-peer again after the path heals
LOSS_SECS=60
FAILS=0
PIDS=""
SUMMARY=""

say ()  { echo "=== $*"; }
fail () { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }
pass () { echo "PASS: $*"; }
now ()  { date +%s.%N; }
secs () { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", b - a }'; }
le ()   { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a <= b) }'; }

cleanup () {
  for p in $PIDS; do kill "$p" 2>/dev/null; done
  sleep 1
  for p in $PIDS; do kill -9 "$p" 2>/dev/null; done
  "$NET" down
}
trap cleanup EXIT

bg () { # log_name ns command...
  local name=$1 ns=$2; shift 2
  ip netns exec "$ns" "$@" >"$LOG/$name.log" 2>&1 &
  LAST_PID=$!
  PIDS="$PIDS $LAST_PID"
}

stop_pid () {
  local p=$1 i
  kill "$p" 2>/dev/null
  for i in $(seq 1 20); do kill -0 "$p" 2>/dev/null || return 0; sleep 0.5; done
  kill -9 "$p" 2>/dev/null
}

mode_a () { ip netns exec fo-a python3 "$PEERMODE" "$MAC_B"; }
mode_b () { ip netns exec fo-b python3 "$PEERMODE" "$MAC_A"; }

start_all () { # log suffix
  bg "sn-$1" fo-sn "$BIN/supernode" -p 7701 -t 5645 -f
  SN_PID=$LAST_PID
  sleep 1
  bg "edge-a-$1" fo-a "$BIN/edge" -c fonet -k fosecret -a 10.97.0.1 -m "$MAC_A" -l 10.98.0.1:7701 -f
  EDGE_A_PID=$LAST_PID
  bg "edge-b-$1" fo-b "$BIN/edge" -c fonet -k fosecret -a 10.97.0.2 -m "$MAC_B" -l 10.98.0.1:7701 -f
  EDGE_B_PID=$LAST_PID
}

stop_all () {
  stop_pid "$EDGE_A_PID"; stop_pid "$EDGE_B_PID"; stop_pid "$SN_PID"
  for n in fo-a fo-b; do
    ip netns exec "$n" nft flush chain inet fotest input
    ip netns exec "$n" nft flush chain inet fotest output
  done
}

wait_p2p () { # seconds; 0 when both edges are peer-to-peer
  local i
  for i in $(seq 1 $(($1 * 2))); do
    ip netns exec fo-a ping -c1 -W1 10.97.0.2 >/dev/null 2>&1
    [ "$(mode_a)" = p2p ] && [ "$(mode_b)" = p2p ] && return 0
    sleep 0.5
  done
  return 1
}

# longest pause between ping replies (ping -D log $1) from the last reply before
# time $2 on; a missing recovery counts until time $3
longest_gap () {
  awk -v t0="$2" -v tend="$3" -F'[][]' '
    /bytes from/ { t = $2 + 0
                   if (t < t0) { last = t; next }
                   if (last != "") { g = t - last; if (g > max) max = g }
                   last = t; after = 1 }
    END { if (!after && last != "") { g = tend - last; if (g > max) max = g }
          printf "%.1f", max + 0 }' "$1"
}

replies_after () {
  awk -v t0="$2" -F'[][]' '/bytes from/ { if ($2 + 0 > t0 + 1) n++ } END { print n + 0 }' "$1"
}

break_path () { # both | one-way
  # B -> A lost (in A's namespace, on the way in)
  ip netns exec fo-a nft add rule inet fotest input ip saddr 10.98.0.12 drop
  if [ "$1" = both ]; then
    # A -> B lost as well
    ip netns exec fo-a nft add rule inet fotest output ip daddr 10.98.0.12 drop
  fi
}

heal_path () {
  ip netns exec fo-a nft flush chain inet fotest input
  ip netns exec fo-a nft flush chain inet fotest output
}

scenario () { # both | one-way
  local name=$1 t_break t_heal t_back gap back i pingpid
  say "direct path breaks: $name"
  start_all "$name"
  if ! wait_p2p 30; then
    fail "$name: edges never got peer-to-peer"
    stop_all; return
  fi
  sleep 3

  ip netns exec fo-a ping -D -i 0.2 -W 1 10.97.0.2 >"$LOG/ping-$name.log" 2>&1 &
  pingpid=$!
  sleep 2

  t_break=$(now)
  break_path "$name"
  for i in $(seq 1 120); do
    [ "$(replies_after "$LOG/ping-$name.log" "$t_break")" -ge 15 ] && break
    sleep 0.5
  done
  gap=$(longest_gap "$LOG/ping-$name.log" "$t_break" "$(now)")
  echo "     longest ping pause after the break: $gap s (A sees B as: $(mode_a))"

  t_heal=$(now)
  heal_path
  t_back=""
  for i in $(seq 1 $((MAX_BACK * 2 + 20))); do
    if [ "$(mode_a)" = p2p ] && [ "$(mode_b)" = p2p ]; then t_back=$(now); break; fi
    sleep 0.5
  done
  kill "$pingpid" 2>/dev/null; wait "$pingpid" 2>/dev/null
  if [ -n "$t_back" ]; then back=$(secs "$t_heal" "$t_back"); else back="> $((MAX_BACK + 10))"; fi
  echo "     peer-to-peer again after the path healed: $back s"
  SUMMARY="$SUMMARY$(printf '%-8s ping pause %6s s   p2p again after %6s s' "$name" "$gap" "$back")\n"

  if [ "$MEASURE_ONLY" != 1 ]; then
    if le "$gap" "$MAX_PAUSE"; then pass "$name: traffic paused at most ${MAX_PAUSE} s"; else fail "$name: traffic paused $gap s"; fi
    if [ -n "$t_back" ] && le "$back" "$MAX_BACK"; then pass "$name: peer-to-peer again"; else fail "$name: not peer-to-peer again ($back s)"; fi
  fi
  stop_all
}

loss_test () {
  local name=loss fallbacks i flow
  say "10% loss on the direct path, traffic from A to B only, ${LOSS_SECS} s: keep the direct path"
  start_all "$name"
  if ! wait_p2p 30; then
    fail "$name: edges never got peer-to-peer"
    stop_all; return
  fi
  sleep 3
  # B swallows the traffic silently (no ICMP back), so nothing but the
  # edges' own checks comes back from B
  ip netns exec fo-b nft add rule inet fotest input udp dport 9999 drop
  # 10% loss each way between the edges only, the supernode is not affected
  ip netns exec fo-a nft add rule inet fotest input  ip saddr 10.98.0.12 numgen random mod 10 0 drop
  ip netns exec fo-a nft add rule inet fotest output ip daddr 10.98.0.12 numgen random mod 10 0 drop
  ip netns exec fo-a bash -c 'while :; do echo x > /dev/udp/10.97.0.2/9999; sleep 0.1; done' >/dev/null 2>&1 &
  flow=$!
  PIDS="$PIDS $flow"
  sleep "$LOSS_SECS"
  kill "$flow" 2>/dev/null
  fallbacks=$(grep -c 'using the supernode' "$LOG/edge-a-$name.log")
  echo "     edge A gave up the direct path: $fallbacks times; A sees B as: $(mode_a)"
  SUMMARY="$SUMMARY$(printf '%-8s gave up the direct path %d times in %d s' "$name" "$fallbacks" "$LOSS_SECS")\n"
  if [ "$MEASURE_ONLY" != 1 ]; then
    if [ "$fallbacks" -eq 0 ]; then pass "$name: kept the direct path"; else fail "$name: gave up the direct path $fallbacks times"; fi
  fi
  stop_all
}

# ---------------------------------------------------------------------------

"$NET" down
"$NET" up || exit 1

scenario both
scenario one-way
loss_test

echo
echo "summary:"
printf '%b' "$SUMMARY"
echo
if [ "$MEASURE_ONLY" = 1 ]; then echo "MEASURED"; exit 0; fi
if [ "$FAILS" -eq 0 ]; then echo "ALL PASSED"; else echo "$FAILS FAILED, logs in $LOG"; fi
exit $(( FAILS > 0 ))
