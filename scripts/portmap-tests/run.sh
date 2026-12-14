#!/bin/bash
# Functional tests for the edge's router port mapping (NAT-PMP, UPnP IGD), with
# a real miniupnpd on a simulated home router; see netsetup.sh for the topology.
#
# usage: sudo run.sh <directory with edge and supernode>
# needs: iproute2, nftables (nft), miniupnpd, python3, ping
#
# Edge A sits behind a typical home router (port-restricted), edge B behind a
# symmetric NAT; without a port mapping they can only talk through the
# supernode. The tests check that
#   1. with --no-port-forwarding the edges stay relayed (the baseline),
#   2. with NAT-PMP the edge gets a mapping, the edges go peer-to-peer, and the
#      mapping is removed when the edge stops,
#   3. the same with UPnP IGD only,
#   4. without any port mapping service the edge carries on through the supernode.

set -u

BIN=$(cd "${1:?usage: run.sh <bin dir>}" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
LOG=${TESTLOG_DIR:-/tmp/portmap-test-logs}
mkdir -p "$LOG"

EDGE_A_PORT=50001
MAC_A=02:00:00:00:00:0A
MAC_B=02:00:00:00:00:0B
P2P_TIMEOUT=40
FAILS=0
PIDS=""

say ()  { echo "=== $*"; }
fail () { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }
pass () { echo "PASS: $*"; }

cleanup () {
  for p in $PIDS; do kill "$p" 2>/dev/null; done
  sleep 1
  for p in $PIDS; do kill -9 "$p" 2>/dev/null; done
  "$HERE/netsetup.sh" down
}
trap cleanup EXIT

bg () { # log_name ns command...   runs in the background, remembers the pid
  local name=$1 ns=$2; shift 2
  ip netns exec "$ns" "$@" >"$LOG/$name.log" 2>&1 &
  LAST_PID=$!
  PIDS="$PIDS $LAST_PID"
}

stop_pid () { # pid: SIGTERM and wait up to 15 s, the edge removes its mapping on the way out
  local p=$1 _
  kill "$p" 2>/dev/null
  for _ in $(seq 1 30); do kill -0 "$p" 2>/dev/null || return 0; sleep 0.5; done
  kill -9 "$p" 2>/dev/null
  return 1
}

start_miniupnpd () { # natpmp | upnp | both
  local natpmp=no upnp=no
  case $1 in natpmp) natpmp=yes ;; upnp) upnp=yes ;; both) natpmp=yes; upnp=yes ;; esac
  # the router's own tables with miniupnpd's chains; forwarding stays allowed
  ip netns exec pm-r1 nft -f - <<'EOF'
table inet filter {
  chain forward { type filter hook forward priority 0; policy accept; jump miniupnpd; }
  chain miniupnpd { }
  chain prerouting { type nat hook prerouting priority -100; policy accept; jump prerouting_miniupnpd; }
  chain postrouting { type nat hook postrouting priority 100; policy accept; jump postrouting_miniupnpd; }
  chain prerouting_miniupnpd { }
  chain postrouting_miniupnpd { }
}
EOF
  cat >"$LOG/miniupnpd.conf" <<EOF
ext_ifname=wan0
listening_ip=lan0
http_port=5000
enable_natpmp=$natpmp
enable_upnp=$upnp
secure_mode=yes
system_uptime=yes
uuid=3f1c2b9e-5d1a-4c6e-9b7d-2a8e4f6c0d11
allow 1024-65535 192.168.1.0/24 1024-65535
deny 0-65535 0.0.0.0/0 0-65535
EOF
  bg "miniupnpd-$1" pm-r1 miniupnpd -f "$LOG/miniupnpd.conf" -d -P "$LOG/miniupnpd.pid"
  MINIUPNPD_PID=$LAST_PID
  sleep 1
}

stop_miniupnpd () {
  stop_pid "$MINIUPNPD_PID"
  ip netns exec pm-r1 nft delete table inet filter 2>/dev/null
}

# UDP port forwardings miniupnpd has put into the router right now
router_mappings () {
  ip netns exec pm-r1 nft list chain inet filter prerouting_miniupnpd 2>/dev/null | grep -c "dport $EDGE_A_PORT .*dnat" || true
}

start_edges () { # log suffix, extra options for edge A
  local suffix=$1; shift
  bg "edge-a-$suffix" pm-a "$BIN/edge" -c pmnet -k pmsecret -a 10.99.0.1 -m "$MAC_A" -l 11.0.0.1:7777 -p "$EDGE_A_PORT" -f "$@"
  EDGE_A_PID=$LAST_PID
  bg "edge-b-$suffix" pm-b "$BIN/edge" -c pmnet -k pmsecret -a 10.99.0.2 -m "$MAC_B" -l 11.0.0.1:7777 -f
  EDGE_B_PID=$LAST_PID
}

stop_edges () {
  stop_pid "$EDGE_A_PID"
  stop_pid "$EDGE_B_PID"
  sleep 2 # let the supernode forget them before the next test
}

# pings A -> B and reports how A reaches B after up to P2P_TIMEOUT seconds
wait_for_p2p () {
  local _ mode=none
  for _ in $(seq 1 "$P2P_TIMEOUT"); do
    ip netns exec pm-a ping -c1 -W1 10.99.0.2 >/dev/null 2>&1
    ip netns exec pm-b ping -c1 -W1 10.99.0.1 >/dev/null 2>&1
    mode=$(ip netns exec pm-a python3 "$HERE/peer_mode.py" "$MAC_B")
    [ "$mode" = "p2p" ] && break
    sleep 1 # successful pings return at once
  done
  echo "$mode"
}

overlay_works () {
  local _
  for _ in $(seq 1 20); do
    ip netns exec pm-a ping -c1 -W1 10.99.0.2 >/dev/null 2>&1 && return 0
  done
  return 1
}

log_has () { grep -q -- "$2" "$LOG/$1.log"; }

# ---------------------------------------------------------------------------

"$HERE/netsetup.sh" down
"$HERE/netsetup.sh" up || exit 1
bg supernode pm-wan "$BIN/supernode" -p 7777 -f
sleep 1

# 1. baseline -----------------------------------------------------------------
say "1. --no-port-forwarding: port-restricted and symmetric NAT stay relayed"
start_miniupnpd both
start_edges baseline --no-port-forwarding
if overlay_works; then pass "overlay reachable through the supernode"; else fail "overlay not reachable"; fi
mode=$(P2P_TIMEOUT=25 wait_for_p2p)
if [ "$mode" != "p2p" ]; then pass "no peer-to-peer without a mapping (mode: $mode)"; else fail "went peer-to-peer without a mapping; the NATs do not behave as intended, the test proves nothing"; fi
if [ "$(router_mappings)" = "0" ]; then pass "no mapping asked for"; else fail "a mapping exists although disabled"; fi
stop_edges
stop_miniupnpd

# 2. / 3. NAT-PMP, UPnP -------------------------------------------------------
for method in natpmp upnp; do
  case $method in natpmp) label="NAT-PMP"; n=2 ;; upnp) label="UPnP"; n=3 ;; esac
  say "$n. $label: the edge maps its port, the edges go peer-to-peer, the mapping goes when the edge stops"
  start_miniupnpd "$method"
  start_edges "$method"
  t0=$(date +%s)
  for _ in $(seq 1 30); do log_has "edge-a-$method" "port mapping: $label router forwards" && break; sleep 0.5; done
  if log_has "edge-a-$method" "port mapping: $label router forwards"; then
    pass "edge reports a $label mapping after $(( $(date +%s) - t0 )) s"
  else
    fail "no $label mapping reported"
  fi
  if [ "$(router_mappings)" = "1" ]; then pass "router forwards UDP $EDGE_A_PORT"; else fail "router has $(router_mappings) forwardings for UDP $EDGE_A_PORT"; fi
  mode=$(wait_for_p2p)
  if [ "$mode" = "p2p" ]; then pass "edges peer-to-peer"; else fail "edges not peer-to-peer (mode: $mode)"; fi
  t0=$(date +%s)
  stop_pid "$EDGE_A_PID"
  if log_has "edge-a-$method" "port mapping: removed forwarding of UDP port $EDGE_A_PORT"; then
    pass "edge removed its mapping on exit ($(( $(date +%s) - t0 )) s to stop)"
  else
    fail "edge did not report removing its mapping"
  fi
  if [ "$(router_mappings)" = "0" ]; then pass "router no longer forwards UDP $EDGE_A_PORT"; else fail "forwarding still in the router"; fi
  stop_edges
  stop_miniupnpd
done

# 4. nothing answers ----------------------------------------------------------
say "4. no port mapping service: the edge carries on through the supernode"
start_edges none
for _ in $(seq 1 30); do log_has edge-a-none "port mapping: no router" && break; sleep 0.5; done
if log_has edge-a-none "port mapping: no router"; then pass "edge reports that no router answered"; else fail "no report about the missing service"; fi
if overlay_works; then pass "overlay reachable through the supernode"; else fail "overlay not reachable"; fi
t0=$(date +%s)
stop_pid "$EDGE_A_PID"
pass "edge stopped in $(( $(date +%s) - t0 )) s"
stop_edges

echo
if [ "$FAILS" -eq 0 ]; then echo "ALL PASSED"; else echo "$FAILS FAILED, logs in $LOG"; fi
exit $(( FAILS > 0 ))
