#!/bin/bash
# Functional tests of the TCP mode (-S2), needs root (network namespaces, iptables),
# iperf3 and python3. Edges run in namespaces where all UDP is dropped.
#
# usage: sudo scripts/tcp-tests/ci.sh <dir containing edge and supernode>
#
# 1. clean network          : ping, iperf3, supernode restart recovery
# 2. impaired link          : 4 Mbit/s, 60 ms, TCP stream chopped into random pieces, overload
# 3. forced disconnections  : every TCP connection is killed after 15 s, for 60 s
# 4. abuse                  : malformed frame and 200 idle connections against the supernode
set -u
BIN=$(cd "$1" && pwd)
S=$(cd "$(dirname "$0")" && pwd)
export TESTLOG_DIR=${TESTLOG_DIR:-/tmp/n2n-testlogs}
FAIL=0
R=$TESTLOG_DIR   # result files: $R/<label>/result.txt

check() { # <description> <command...>: PASS when the command succeeds
    local d=$1; shift
    if "$@"; then echo "PASS  $d"; else echo "FAIL  $d"; FAIL=1; fi
}
loss() { # percent loss of a "ping ..." line in a result file
    grep "^$2" "$R/$1/result.txt" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+' || echo 100
}
mbit() { # Mbit/s of an "iperf3 ..." line in a result file, 0 if it failed
    grep "^$2" "$R/$1/result.txt" | grep -oE '[0-9.]+ Mbit/s' | head -n 1 | cut -d ' ' -f 1 | grep . || echo 0
}
atleast() { # <value> <minimum>
    awk -v v="$1" -v m="$2" 'BEGIN { exit !(v >= m) }'
}
flood_ran() { # <label>: the overload test did push traffic into the edge (at least 20 MB)
    local mb
    mb=$(grep "^flood handed to the edge" "$R/$1/result.txt" | grep -oE '[0-9]+ MB' | cut -d ' ' -f 1)
    [ "${mb:-0}" -ge 20 ]
}
alive() { # <label>
    grep -q "edges alive *yes" "$R/$1/result.txt"
}
command -v iperf3 >/dev/null || { echo "FAIL  iperf3 is not installed"; exit 1; }

bash "$S/run_test.sh" "$BIN" clean >/dev/null 2>&1
check "clean: ping"                         [ "$(loss clean 'ping e1->e2')" -le 10 ]
T1=$(mbit clean 'iperf3 e1->e2 (1 stream)'); T8=$(mbit clean 'iperf3 e1->e2 (8 streams)')
check "clean: iperf3 1 stream ${T1} Mbit/s >= 20"  atleast "$T1" 20
check "clean: iperf3 8 streams ${T8} Mbit/s >= 20" atleast "$T8" 20
check "clean: overload test ran"            flood_ran clean
check "clean: ping after supernode restart" [ "$(loss clean 'ping 20s after SN restart')" -le 10 ]
check "clean: edges alive"                  alive clean

bash "$S/run_test.sh" "$BIN" impaired --delay 0.06 --rate 4e6 --maxchunk 900 >/dev/null 2>&1
check "impaired: ping"                      [ "$(loss impaired 'ping e1->e2')" -le 10 ]
T1=$(mbit impaired 'iperf3 e1->e2 (1 stream)'); T8=$(mbit impaired 'iperf3 e1->e2 (8 streams)')
check "impaired: iperf3 1 stream ${T1} Mbit/s >= 1.5 (4 Mbit/s link)"  atleast "$T1" 1.5
check "impaired: iperf3 8 streams ${T8} Mbit/s >= 1.5 (4 Mbit/s link)" atleast "$T8" 1.5
check "impaired: overload test ran"         flood_ran impaired
REC=$(grep "^recovery after overload" "$R/impaired/result.txt" | grep -oE '[0-9]+s' | tr -d s); REC=${REC:-60}
check "impaired: recovers after overload (${REC}s <= 30s)" [ "$REC" -le 30 ]
check "impaired: ping after recovery"       [ "$(loss impaired 'ping after overload')" -le 20 ]
check "impaired: edges alive"               alive impaired

RC=$(bash "$S/run_reconnect.sh" "$BIN" reconnect 2>/dev/null | tail -1)
RL=$(grep -oE '[0-9.]+% packet loss' "$R/reconnect/ping.txt" | grep -oE '^[0-9]+' || echo 100)
check "reconnect: loss ${RL}% <= 40%"       [ "$RL" -le 40 ]
check "reconnect: edge alive"               grep -q "e1 alive: yes" <<< "$RC"

# abuse
bash "$S/netsetup.sh" down; bash "$S/netsetup.sh" up >/dev/null
ip netns exec sn "$BIN/supernode" -p 7777 -f >"$R/abuse-sn.log" 2>&1 & SN=$!
sleep 1
ABUSE=$(ip netns exec e1 python3 -I "$S/abuse.py" 50)
check "abuse: supernode alive"                   kill -0 "$SN"
check "abuse: malformed frame closes connection" grep -q "closed by SN: True" <<< "$ABUSE"
check "abuse: idle connections cleaned up"       grep -q "200/200" <<< "$ABUSE"
kill "$SN" 2>/dev/null; sleep 1; bash "$S/netsetup.sh" down

for f in clean impaired; do echo "--- $f"; cat "$R/$f/result.txt"; done
exit $FAIL
