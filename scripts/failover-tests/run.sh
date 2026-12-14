#!/bin/bash
# Functional tests for supernode failover; see netsetup.sh for the topology.
#
# usage: sudo run.sh <directory with edge and supernode>
#        sudo TESTS="idle" run.sh <dir>        only some groups (scenarios, loss, idle)
#        sudo MEASURE_ONLY=1 run.sh <dir>   only report times, assert nothing
#                                           (to measure an older build)
# needs: iproute2, nftables (nft), python3, ping
#
# Both edges are kept on the supernodes (-S1 over UDP, -S2 over TCP), so their
# traffic depends on a working supernode. For each mode, the supernode edge A
# uses fails in two ways:
#   stop   its process is stopped (SIGSTOP): silent, no error, no TCP reset
#   block  its port is blocked for edge A only (packets dropped silently),
#          the supernode keeps working for everybody else
# Reported: how long until edge A is registered with the other supernode, and
# the longest pause in a ping from A to B (5 per second) relayed through the
# supernodes. Then, with 10% random packet loss on edge A's link for 90 s (UDP
# and TCP mode), the edge must not give up on its supernode.
# Idle (no traffic for 30 s), edge A stops its liveness PINGs: it may send at most
# IDLE_MAX_PACKETS UDP packets to the supernodes in IDLE_SECS. Then its supernode
# is blocked while it is idle, and a ping started afterwards must get through
# within MAX_OUTAGE s again (UDP and TCP mode).

set -u

BIN=$(cd "${1:?usage: run.sh <bin dir>}" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
LOG=${TESTLOG_DIR:-/tmp/failover-test-logs}
MEASURE_ONLY=${MEASURE_ONLY:-0}
mkdir -p "$LOG"

MAX_SWITCH=9         # seconds, edge A registered with the other supernode
MAX_OUTAGE=10        # seconds, longest pause of the relayed ping
GIVE_UP=90           # seconds before a measurement is abandoned
LOSS_SECS=90
LOSS_PCT=${LOSS_PCT:-10}   # random loss on edge A's link in the loss tests
IDLE_SECS=30         # idle measurement
IDLE_MAX_PACKETS=8   # UDP packets to the supernodes in IDLE_SECS while idle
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
  for p in $PIDS; do kill -CONT "$p" 2>/dev/null; kill "$p" 2>/dev/null; done
  sleep 1
  for p in $PIDS; do kill -9 "$p" 2>/dev/null; done
  "$HERE/netsetup.sh" down
}
trap cleanup EXIT

bg () { # log_name ns command...
  local name=$1 ns=$2; shift 2
  ip netns exec "$ns" "$@" >"$LOG/$name.log" 2>&1 &
  LAST_PID=$!
  PIDS="$PIDS $LAST_PID"
}

stop_pid () {
  local p=$1 _
  kill -CONT "$p" 2>/dev/null
  kill "$p" 2>/dev/null
  for _ in $(seq 1 20); do kill -0 "$p" 2>/dev/null || return 0; sleep 0.5; done
  kill -9 "$p" 2>/dev/null
}

start_supernodes () { # log suffix
  bg "sn7701-$1" fo-sn "$BIN/supernode" -p 7701 -t 5645 -l 10.98.0.1:7702 -f
  SN_PID_7701=$LAST_PID
  bg "sn7702-$1" fo-sn "$BIN/supernode" -p 7702 -t 5646 -l 10.98.0.1:7701 -f
  SN_PID_7702=$LAST_PID
  sleep 2
}

stop_supernodes () {
  stop_pid "$SN_PID_7701"
  stop_pid "$SN_PID_7702"
}

start_edges () { # log suffix, solitude option (-S1 or -S2)
  bg "edge-a-$1" fo-a "$BIN/edge" -c fonet -k fosecret -a 10.97.0.1 -m 02:00:00:00:01:0A \
     -l 10.98.0.1:7701 -l 10.98.0.1:7702 "$2" -f
  EDGE_A_PID=$LAST_PID
  bg "edge-b-$1" fo-b "$BIN/edge" -c fonet -k fosecret -a 10.97.0.2 -m 02:00:00:00:01:0B \
     -l 10.98.0.1:7701 -l 10.98.0.1:7702 "$2" -f
  EDGE_B_PID=$LAST_PID
}

stop_edges () {
  stop_pid "$EDGE_A_PID"
  stop_pid "$EDGE_B_PID"
}

current_a () { ip netns exec fo-a python3 "$HERE/current_sn.py"; }

wait_ready () { # edge A registered and the overlay working
  local _ sn
  for _ in $(seq 1 60); do
    sn=$(current_a)
    if [ "$sn" != "none" ] && ip netns exec fo-a ping -c1 -W1 10.97.0.2 >/dev/null 2>&1; then
      echo "$sn"; return 0
    fi
    sleep 0.5
  done
  echo none; return 1
}

# longest pause between ping replies (ping -D log $1) from the last reply before
# the failure (time $2) on; a missing recovery counts until time $3
longest_gap () {
  awk -v t0="$2" -v tend="$3" -F'[][]' '
    /bytes from/ { t = $2 + 0
                   if (t < t0) { last = t; next }
                   if (last != "") { g = t - last; if (g > max) max = g }
                   last = t; after = 1 }
    END { if (!after && last != "") { g = tend - last; if (g > max) max = g }
          printf "%.1f", max + 0 }' "$1"
}

# replies at least 1 s after time $2
replies_after () {
  awk -v t0="$2" -F'[][]' '/bytes from/ { if ($2 + 0 > t0 + 1) n++ } END { print n + 0 }' "$1"
}

block () { # port: drop edge A's packets to it, silently, both protocols
  ip netns exec fo-sn nft add rule inet fotest input ip saddr 10.98.0.11 udp dport "$1" drop
  ip netns exec fo-sn nft add rule inet fotest input ip saddr 10.98.0.11 tcp dport "$1" drop
}

unblock () { ip netns exec fo-sn nft flush chain inet fotest input; }

scenario () { # mode(udp|tcp) failure(stop|block)
  local mode=$1 failure=$2 opt name sn other t_fail t_switch sw gap _ cur pingpid
  case $mode in udp) opt=-S1 ;; tcp) opt=-S2 ;; esac
  name="$mode-$failure"
  say "$mode (${opt}), supernode $failure"

  start_supernodes "$name"
  start_edges "$name" "$opt"
  sn=$(wait_ready)
  if [ "$sn" = "none" ]; then
    fail "$name: edge A never got ready"
    stop_edges; stop_supernodes; return
  fi
  # settle: the edge compares the supernodes' load a few seconds after it
  # starts and may move then; take the supernode it uses right before failing it
  sleep 10
  sn=$(current_a)
  if [ "$sn" = "none" ]; then
    fail "$name: edge A not registered after settling"
    stop_edges; stop_supernodes; return
  fi
  other=$([ "$sn" = 7701 ] && echo 7702 || echo 7701)

  ip netns exec fo-a ping -D -i 0.2 -W 1 10.97.0.2 >"$LOG/ping-$name.log" 2>&1 &
  pingpid=$!
  sleep 2

  t_fail=$(now)
  if [ "$failure" = stop ]; then
    if [ "$sn" = 7701 ]; then kill -STOP "$SN_PID_7701"; else kill -STOP "$SN_PID_7702"; fi
  else
    block "$sn"
  fi

  t_switch=""
  for _ in $(seq 1 $((GIVE_UP * 5))); do
    cur=$(current_a)
    if [ "$cur" = "$other" ]; then t_switch=$(now); break; fi
    sleep 0.2
  done

  # let the ping recover (or not) before measuring its pauses
  for _ in $(seq 1 $((GIVE_UP * 2))); do
    [ "$(replies_after "$LOG/ping-$name.log" "$t_fail")" -ge 10 ] && break
    sleep 0.5
  done
  kill "$pingpid" 2>/dev/null; wait "$pingpid" 2>/dev/null
  gap=$(longest_gap "$LOG/ping-$name.log" "$t_fail" "$(now)")

  if [ -n "$t_switch" ]; then sw=$(secs "$t_fail" "$t_switch"); else sw="> $GIVE_UP"; fi
  echo "     edge A moved $sn -> $other after: $sw s; longest ping pause: $gap s"
  SUMMARY="$SUMMARY$(printf '%-12s switch %8s s   pause %6s s' "$name" "$sw" "$gap")\n"

  if [ "$MEASURE_ONLY" != 1 ]; then
    if [ -n "$t_switch" ] && le "$sw" "$MAX_SWITCH"; then pass "$name: switched within ${MAX_SWITCH} s"; else fail "$name: switch took $sw s"; fi
    if le "$gap" "$MAX_OUTAGE"; then pass "$name: relayed traffic paused at most ${MAX_OUTAGE} s"; else fail "$name: relayed traffic paused $gap s"; fi
  fi

  unblock
  stop_edges
  stop_supernodes
}

# Edge A must not give up on its supernode because of random loss. (The edge
# may still move now and then when its periodic load comparison of the
# supernodes, every 30 s, prefers the other one; that is not counted.)
loss_test () { # <proto: udp | tcp>
  local proto=$1 name="$1-loss" start_sn cur moves=0 last giveups end mode
  [ "$proto" = tcp ] && mode=-S2 || mode=-S1
  say "$proto ($mode), ${LOSS_PCT}% random loss on edge A's link for ${LOSS_SECS} s: no giving up on the supernode"
  start_supernodes "$name"
  start_edges "$name" "$mode"
  start_sn=$(wait_ready)
  sleep 3
  ip netns exec fo-a nft add rule inet fotest input  "$proto" sport '{ 7701, 7702 }' numgen random mod 100 lt "$LOSS_PCT" drop
  ip netns exec fo-a nft add rule inet fotest output "$proto" dport '{ 7701, 7702 }' numgen random mod 100 lt "$LOSS_PCT" drop
  last=$start_sn
  # by the clock: each look at the edge takes time too
  end=$(( $(date +%s) + LOSS_SECS ))
  while [ "$(date +%s)" -lt "$end" ]; do
    cur=$(current_a)
    if [ "$cur" != "none" ] && [ "$cur" != "$last" ]; then moves=$((moves + 1)); last=$cur; fi
    sleep 0.5
  done
  ip netns exec fo-a nft flush chain inet fotest input
  ip netns exec fo-a nft flush chain inet fotest output
  giveups=$(grep -c -E 'has not answered|not responding|timed out|failed, retrying' "$LOG/edge-a-$name.log")
  echo "     gave up on a supernode: $giveups times; moves between supernodes: $moves"
  SUMMARY="$SUMMARY$(printf '%-12s gave up %d times, moved %d times in %d s with %d%% loss' "$name" "$giveups" "$moves" "$LOSS_SECS" "$LOSS_PCT")\n"
  if [ "$MEASURE_ONLY" != 1 ]; then
    if [ "$giveups" -eq 0 ]; then pass "$name: never gave up on a working supernode"; else fail "$name: gave up $giveups times"; fi
  fi
  stop_edges
  stop_supernodes
}

# Idle edge: no liveness PINGs, and a supernode that died during the quiet time
# is still left quickly once there is traffic again.
idle_test () { # <mode: udp | tcp>
  local mode=$1 name="$1-idle" opt sn other _ t_fail t_ping pingpid gap pkts paused
  [ "$mode" = tcp ] && opt=-S2 || opt=-S1
  say "$mode (${opt}), idle edge: liveness PINGs paused, a supernode lost meanwhile is left quickly"
  start_supernodes "$name"
  start_edges "$name" "$opt"
  sn=$(wait_ready)
  if [ "$sn" = "none" ]; then
    fail "$name: edge A never got ready"
    stop_edges; stop_supernodes; return
  fi

  # 30 s after the last traffic (wait_ready's ping) the edge goes idle
  paused=""
  for _ in $(seq 1 90); do
    if grep -q 'liveness PINGs paused' "$LOG/edge-a-$name.log"; then paused=1; break; fi
    sleep 0.5
  done
  if [ -z "$paused" ] && [ "$MEASURE_ONLY" != 1 ]; then
    fail "$name: edge A never paused its PINGs"
    stop_edges; stop_supernodes; return
  fi

  if [ "$mode" = udp ]; then
    ip netns exec fo-a nft add rule inet fotest output ip daddr 10.98.0.1 udp dport '{ 7701, 7702 }' counter
    sleep "$IDLE_SECS"
    pkts=$(ip netns exec fo-a nft list chain inet fotest output | grep -o 'packets [0-9]*' | awk '{ print $2 }')
    ip netns exec fo-a nft flush chain inet fotest output
    echo "     idle: $pkts packets to the supernodes in $IDLE_SECS s"
    SUMMARY="$SUMMARY$(printf '%-12s %s packets to the supernodes in %d s idle' "$name" "$pkts" "$IDLE_SECS")\n"
    if [ "$MEASURE_ONLY" != 1 ]; then
      if [ "$pkts" -le "$IDLE_MAX_PACKETS" ]; then pass "$name: at most $IDLE_MAX_PACKETS packets idle"; else fail "$name: $pkts packets idle"; fi
    fi
  fi

  sn=$(current_a)
  other=$([ "$sn" = 7701 ] && echo 7702 || echo 7701)
  t_fail=$(now)
  block "$sn"
  sleep 2
  t_ping=$(now)
  ip netns exec fo-a ping -D -i 0.2 -W 1 10.97.0.2 >"$LOG/ping-$name.log" 2>&1 &
  pingpid=$!
  for _ in $(seq 1 $((GIVE_UP * 2))); do
    [ "$(replies_after "$LOG/ping-$name.log" "$t_fail")" -ge 10 ] && break
    sleep 0.5
  done
  kill "$pingpid" 2>/dev/null; wait "$pingpid" 2>/dev/null
  # from the first ping on (2 s after the block): before it there was nothing to send
  gap=$(awk -v t0="$t_ping" -F'[][]' '/bytes from/ { printf "%.1f", $2 - t0; found = 1; exit }
                                     END { if (!found) printf "%d", 999 }' "$LOG/ping-$name.log")
  echo "     supernode $sn blocked while idle; first ping reply after $gap s; now on $(current_a) (other: $other)"
  SUMMARY="$SUMMARY$(printf '%-12s first reply %6s s after traffic resumed (supernode lost while idle)' "$name" "$gap")\n"
  if [ "$MEASURE_ONLY" != 1 ]; then
    if le "$gap" "$MAX_OUTAGE"; then pass "$name: traffic through again within ${MAX_OUTAGE} s"; else fail "$name: traffic through again only after $gap s"; fi
  fi
  unblock
  stop_edges
  stop_supernodes
}

# ---------------------------------------------------------------------------

"$HERE/netsetup.sh" down
"$HERE/netsetup.sh" up || exit 1

# TESTS="..." runs only some groups: scenarios, loss, idle
TESTS=${TESTS:-"scenarios loss idle"}
for group in $TESTS; do
  case $group in
    scenarios)
      for mode in udp tcp; do
        for failure in stop block; do
          scenario "$mode" "$failure"
        done
      done ;;
    loss) loss_test udp; loss_test tcp ;;
    idle) idle_test udp; idle_test tcp ;;
    *) echo "unknown test group: $group"; exit 2 ;;
  esac
done

echo
echo "summary:"
printf '%b' "$SUMMARY"
echo
if [ "$MEASURE_ONLY" = 1 ]; then echo "MEASURED"; exit 0; fi
if [ "$FAILS" -eq 0 ]; then echo "ALL PASSED"; else echo "$FAILS FAILED, logs in $LOG"; fi
exit $(( FAILS > 0 ))
