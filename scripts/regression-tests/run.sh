#!/bin/bash
# Regression tests for bugs that once made it into tcp-improve, in network
# namespaces (topology: ../failover-tests/netsetup.sh, supernodes on
# 10.98.0.1, edges A 10.98.0.11 and B 10.98.0.12).
#
# usage: sudo run.sh <directory with edge and supernode>
# needs: iproute2, nftables (nft), python3, ping
#
#   tcp-auto-ip   TCP mode (-S2) without -a: the supernode hands out the IP
#                 address. The bootstrap used to drop its request while the
#                 non-blocking connect() was pending, and retried forever.
#   tcp-refused   TCP mode, supernode port refused: the bootstrap kept the dead
#                 socket, which stayed readable: 100 % CPU and millions of log
#                 lines.
#   daemon        default (daemon) mode: fork() keeps only the calling thread,
#                 the resolver and router port mapping threads were lost.
#   federation    three federated supernodes: edge A on the third one, edge B
#                 moves from the first to the second. The third supernode kept
#                 forwarding to B's first supernode (the association update
#                 never ran), so A could not reach B for about three minutes.
#   rotation      all three supernodes unreachable, then only the second one
#                 comes back: once all were marked bad, the edge kept retrying
#                 the one that failed last, and the 30 s sweep reset the marks
#                 in the middle of a switch.

set -u

BIN=$(cd "${1:?usage: run.sh <bin dir>}" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
NET="$HERE/../failover-tests/netsetup.sh"
CURSN="$HERE/../failover-tests/current_sn.py"
LOG=${TESTLOG_DIR:-/tmp/regression-test-logs}
mkdir -p "$LOG"

MAX_FED_PAUSE=20     # seconds, A -> B after B moved (B itself needs ~5-10 s)
ROT_DOWN=20          # seconds all supernodes are unreachable (all get marked bad)
MAX_ROT_SECS=12      # seconds to find the one supernode that came back
FAILS=0
PIDS=""

say ()  { echo "=== $*"; }
fail () { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }
pass () { echo "PASS: $*"; }

cleanup () {
  for p in $PIDS; do kill "$p" 2>/dev/null; done
  pkill -f "$BIN/edge -c regnet" 2>/dev/null
  sleep 1
  for p in $PIDS; do kill -9 "$p" 2>/dev/null; done
  pkill -9 -f "$BIN/edge -c regnet" 2>/dev/null
  "$NET" down
}
trap cleanup EXIT

bg () { # log_name ns command...
  local name=$1 ns=$2; shift 2
  ip netns exec "$ns" "$@" >"$LOG/$name.log" 2>&1 &
  LAST_PID=$!
  PIDS="$PIDS $LAST_PID"
}

stop_all () {
  for p in $PIDS; do kill "$p" 2>/dev/null; done
  pkill -f "$BIN/edge -c regnet" 2>/dev/null
  sleep 1
  for p in $PIDS; do kill -9 "$p" 2>/dev/null; done
  PIDS=""
  ip netns exec fo-sn nft flush chain inet fotest input
  for n in fo-a fo-b; do
    ip netns exec $n nft flush chain inet fotest input
    ip netns exec $n nft flush chain inet fotest output
  done
}

# only let an edge talk to the given supernode port (both directions, so
# that a supernode it left can no longer reach it either), and never
# directly to the other edge: everything goes through the supernodes
only_sn () { # namespace port
  local ns=$1 other others=""
  for q in 7701 7702 7703; do [ "$q" != "$2" ] && others="$others${others:+, }$q"; done
  [ "$ns" = fo-a ] && other=10.98.0.12 || other=10.98.0.11
  ip netns exec "$ns" nft flush chain inet fotest input
  ip netns exec "$ns" nft flush chain inet fotest output
  ip netns exec "$ns" nft add rule inet fotest output ip daddr 10.98.0.1 udp dport "{ $others }" drop
  ip netns exec "$ns" nft add rule inet fotest input  ip saddr 10.98.0.1 udp sport "{ $others }" drop
  ip netns exec "$ns" nft add rule inet fotest output ip daddr "$other" drop
  ip netns exec "$ns" nft add rule inet fotest input  ip saddr "$other" drop
}

tap_ip () { # log file -> address the edge configured
  sed -n 's/.*created local tap device IP: \([0-9.]*\),.*/\1/p' "$1" | head -n 1
}

# ---------------------------------------------------------------------------
test_tcp_auto_ip () {
  local _ ipa ipb
  say "TCP mode (-S2) without -a: address from the supernode"
  bg sn-tcp fo-sn "$BIN/supernode" -p 7701 -f
  sleep 1
  bg edge-a-tcp fo-a "$BIN/edge" -c regnet -k regsecret -I reg-a -l 10.98.0.1:7701 -S2 -f
  bg edge-b-tcp fo-b "$BIN/edge" -c regnet -k regsecret -I reg-b -l 10.98.0.1:7701 -S2 -f
  for _ in $(seq 1 30); do
    ipa=$(tap_ip "$LOG/edge-a-tcp.log"); ipb=$(tap_ip "$LOG/edge-b-tcp.log")
    [ -n "$ipa" ] && [ -n "$ipb" ] && break
    sleep 0.5
  done
  # (-I: the first proposal is a hash of the description, which defaults to
  # the hostname; both edges share one here, real devices do not)
  if [ -n "$ipa" ] && [ "$ipa" = "$ipb" ]; then
    fail "tcp-auto-ip: both edges got the same address $ipa"
  elif [ -n "$ipa" ] && [ -n "$ipb" ]; then
    pass "tcp-auto-ip: both edges got an address ($ipa, $ipb) within 15 s"
    if ip netns exec fo-a ping -c 3 -W 2 "$ipb" >/dev/null 2>&1; then
      pass "tcp-auto-ip: edges reach each other"
    else
      fail "tcp-auto-ip: no ping between the edges"
    fi
  else
    fail "tcp-auto-ip: no address after 15 s (A: '${ipa}', B: '${ipb}')"
  fi
  stop_all
}

# ---------------------------------------------------------------------------
test_tcp_refused () {
  local pid ticks lines
  say "TCP mode, supernode port refused: the edge retries without spinning"
  bg edge-refused fo-a "$BIN/edge" -c regnet -k regsecret -I reg-a -l 10.98.0.1:7799 -S2 -f
  pid=$LAST_PID
  sleep 8
  # utime + stime of the edge, in clock ticks (usually 100 per second)
  ticks=$(pgrep -P "$pid" -f "$BIN/edge" | head -n 1 | xargs -I{} awk '{ print $14 + $15 }' /proc/{}/stat 2>/dev/null)
  [ -z "$ticks" ] && ticks=$(awk '{ print $14 + $15 }' "/proc/$pid/stat" 2>/dev/null)
  lines=$(wc -l < "$LOG/edge-refused.log")
  echo "     cpu ticks in 8 s: ${ticks:-?}, log lines: $lines"
  if [ -n "$ticks" ] && [ "$ticks" -lt 100 ] && [ "$lines" -lt 500 ]; then
    pass "tcp-refused: no busy loop"
  else
    fail "tcp-refused: busy loop (cpu ticks ${ticks:-?}, $lines log lines in 8 s)"
  fi
  stop_all
}

# ---------------------------------------------------------------------------
test_daemon () {
  local _ pid fg_threads d_threads
  say "daemon mode keeps the resolver and port mapping threads"
  bg sn-daemon fo-sn "$BIN/supernode" -p 7701 -f
  sleep 1

  # reference: foreground
  bg edge-fg fo-a "$BIN/edge" -c regnet -k regsecret -a 10.97.0.1 -l 10.98.0.1:7701 -f
  pid=$LAST_PID
  sleep 6
  fg_threads=$(ls "/proc/$pid/task" 2>/dev/null | wc -l)
  kill "$pid"; sleep 2

  # daemon (no -f): the parent exits, find the daemon
  ip netns exec fo-a "$BIN/edge" -c regnet -k regsecret -a 10.97.0.1 -l 10.98.0.1:7701 >"$LOG/edge-daemon.log" 2>&1
  pid=""
  for _ in $(seq 1 20); do
    pid=$(pgrep -f "$BIN/edge -c regnet" | head -n 1)
    [ -n "$pid" ] && break
    sleep 0.5
  done
  if [ -z "$pid" ]; then
    fail "daemon: no edge daemon running"
    stop_all; return
  fi
  sleep 6
  d_threads=$(ls "/proc/$pid/task" 2>/dev/null | wc -l)
  echo "     threads: foreground $fg_threads, daemon $d_threads"
  if [ "$fg_threads" -ge 3 ] && [ "$d_threads" -eq "$fg_threads" ]; then
    pass "daemon: same threads as in the foreground ($d_threads)"
  else
    fail "daemon: $d_threads threads, foreground $fg_threads"
  fi
  if ip netns exec fo-a ping -c 2 -W 2 10.97.0.1 >/dev/null 2>&1; then :; fi
  kill "$pid"
  for _ in $(seq 1 10); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
  if kill -0 "$pid" 2>/dev/null; then
    fail "daemon: still running 5 s after SIGTERM"
    kill -9 "$pid"
  else
    pass "daemon: exits on SIGTERM"
  fi
  stop_all
}

# ---------------------------------------------------------------------------
test_federation () {
  local p q o _ b gap t_move
  say "three federated supernodes: A reaches B soon after B moved"
  for p in 7701 7702 7703; do
    o=""
    for q in 7701 7702 7703; do [ "$q" != "$p" ] && o="$o -l 10.98.0.1:$q"; done
    # shellcheck disable=SC2086
    bg "sn-fed-$p" fo-sn "$BIN/supernode" -p "$p" -t $((p - 2000)) $o -f
  done
  sleep 2
  # B may only use 7701 at first (the third supernode learns: B is behind 7701)
  only_sn fo-a 7703
  only_sn fo-b 7701
  bg edge-a-fed fo-a "$BIN/edge" -c regnet -k regsecret -a 10.97.0.1 -l 10.98.0.1:7703 -S1 -f
  bg edge-b-fed fo-b "$BIN/edge" -c regnet -k regsecret -a 10.97.0.2 -l 10.98.0.1:7701 -l 10.98.0.1:7702 -S1 -f
  for _ in $(seq 1 30); do
    [ "$(ip netns exec fo-b python3 "$CURSN")" = 7701 ] && \
      ip netns exec fo-a ping -c 1 -W 1 10.97.0.2 >/dev/null 2>&1 && break
    sleep 1
  done
  if [ "$(ip netns exec fo-b python3 "$CURSN")" != 7701 ]; then
    fail "federation: B not on 7701"
    stop_all; return
  fi
  # A's traffic to B goes 7703 -> 7701 for a while
  ip netns exec fo-a ping -c 10 -i 0.5 -W 1 10.97.0.2 >/dev/null 2>&1

  ip netns exec fo-a ping -D -i 0.5 -W 1 10.97.0.2 >"$LOG/ping-fed.log" 2>&1 &
  local pingpid=$!
  sleep 2
  t_move=$(date +%s.%N)
  # now B may only use 7702
  only_sn fo-b 7702
  for _ in $(seq 1 90); do
    b=$(ip netns exec fo-b python3 "$CURSN")
    [ "$b" = 7702 ] && \
      [ "$(awk -v t0="$t_move" -F'[][]' '/bytes from/ { if ($2 + 0 > t0 + 1) n++ } END { print n + 0 }' "$LOG/ping-fed.log")" -ge 10 ] && break
    sleep 1
  done
  kill "$pingpid" 2>/dev/null; wait "$pingpid" 2>/dev/null
  gap=$(awk -v t0="$t_move" -v tend="$(date +%s.%N)" -F'[][]' '
    /bytes from/ { t = $2 + 0
                   if (t < t0) { last = t; next }
                   if (last != "") { g = t - last; if (g > max) max = g }
                   last = t; after = 1 }
    END { if (!after && last != "") { g = tend - last; if (g > max) max = g }
          printf "%.1f", max + 0 }' "$LOG/ping-fed.log")
  echo "     A on $(ip netns exec fo-a python3 "$CURSN"), B on $(ip netns exec fo-b python3 "$CURSN"); longest pause of A's ping to B: $gap s"
  if awk -v g="$gap" -v m="$MAX_FED_PAUSE" 'BEGIN { exit !(g <= m) }'; then
    pass "federation: A reached B again within ${MAX_FED_PAUSE} s"
  else
    fail "federation: A could not reach B for $gap s"
  fi
  stop_all
}

# ---------------------------------------------------------------------------
test_rotation () {
  local p q o _ t0 t1 secs
  say "all supernodes unreachable, then only 7702 back: the edge finds it"
  for p in 7701 7702 7703; do
    o=""
    for q in 7701 7702 7703; do [ "$q" != "$p" ] && o="$o -l 10.98.0.1:$q"; done
    # shellcheck disable=SC2086
    bg "sn-rot-$p" fo-sn "$BIN/supernode" -p "$p" -t $((p - 2000)) $o -f
  done
  sleep 2
  bg edge-a-rot fo-a "$BIN/edge" -c regnet -k regsecret -a 10.97.0.1 \
     -l 10.98.0.1:7701 -l 10.98.0.1:7702 -l 10.98.0.1:7703 -S1 -f
  for _ in $(seq 1 20); do
    [ "$(ip netns exec fo-a python3 "$CURSN")" != none ] && break
    sleep 1
  done
  echo "     registered on $(ip netns exec fo-a python3 "$CURSN"), now blocking all supernodes for ${ROT_DOWN} s"
  ip netns exec fo-a nft add rule inet fotest output ip daddr 10.98.0.1 udp dport '{ 7701, 7702, 7703 }' drop
  ip netns exec fo-a nft add rule inet fotest input  ip saddr 10.98.0.1 udp sport '{ 7701, 7702, 7703 }' drop
  sleep "$ROT_DOWN"
  only_sn fo-a 7702
  t0=$(date +%s.%N)
  for _ in $(seq 1 120); do
    [ "$(ip netns exec fo-a python3 "$CURSN")" = 7702 ] && break
    sleep 0.5
  done
  t1=$(date +%s.%N)
  secs=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.1f", b - a }')
  echo "     on $(ip netns exec fo-a python3 "$CURSN") after $secs s"
  if [ "$(ip netns exec fo-a python3 "$CURSN")" = 7702 ] && \
     awk -v s="$secs" -v m="$MAX_ROT_SECS" 'BEGIN { exit !(s <= m) }'; then
    pass "rotation: registered with 7702 within ${MAX_ROT_SECS} s"
  else
    fail "rotation: not on 7702 within ${MAX_ROT_SECS} s ($secs s)"
  fi
  stop_all
}

# ---------------------------------------------------------------------------

"$NET" down
"$NET" up || exit 1

# TESTS="federation rotation" run.sh ... runs only those
for t in ${TESTS:-tcp_auto_ip tcp_refused daemon federation rotation}; do
  "test_$t"
done

echo
if [ "$FAILS" -eq 0 ]; then echo "ALL PASSED"; else echo "$FAILS FAILED, logs in $LOG"; fi
exit $(( FAILS > 0 ))
