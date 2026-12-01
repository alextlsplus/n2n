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

check() { # <description> <condition result 0/1>
    if [ "$2" = 0 ]; then echo "PASS  $1"; else echo "FAIL  $1"; FAIL=1; fi
}
loss() { # percent loss of a "ping ..." line in a result file
    grep "^$2" "$TESTLOG_DIR/$1/result.txt" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+' || echo 100
}

bash "$S/run_test.sh" "$BIN" clean >/dev/null 2>&1
check "clean: ping"                       $([ "$(loss clean 'ping e1->e2')" -le 10 ]; echo $?)
check "clean: ping after supernode restart" $([ "$(loss clean 'ping 20s after SN restart')" -le 10 ]; echo $?)
check "clean: edges alive"                $(grep -q "edges alive *yes" $TESTLOG_DIR/clean/result.txt; echo $?)

bash "$S/run_test.sh" "$BIN" impaired --delay 0.06 --rate 4e6 --maxchunk 900 >/dev/null 2>&1
check "impaired: ping"                    $([ "$(loss impaired 'ping e1->e2')" -le 10 ]; echo $?)
REC=$(grep "^recovery after overload" $TESTLOG_DIR/impaired/result.txt | grep -oE '[0-9]+s' | tr -d s); REC=${REC:-60}
check "impaired: recovers after overload (${REC}s <= 30s)" $([ "$REC" -le 30 ]; echo $?)
check "impaired: ping after recovery"     $([ "$(loss impaired 'ping after overload')" -le 20 ]; echo $?)
check "impaired: edges alive"             $(grep -q "edges alive *yes" $TESTLOG_DIR/impaired/result.txt; echo $?)

RC=$(bash "$S/run_reconnect.sh" "$BIN" reconnect 2>/dev/null | tail -1)
RL=$(grep -oE '[0-9.]+% packet loss' $TESTLOG_DIR/reconnect/ping.txt | grep -oE '^[0-9]+' || echo 100)
check "reconnect: loss ${RL}% <= 40%"     $([ "$RL" -le 40 ]; echo $?)
check "reconnect: edge alive"             $(echo "$RC" | grep -q "e1 alive: yes"; echo $?)

# abuse
bash "$S/netsetup.sh" down; bash "$S/netsetup.sh" up >/dev/null
ip netns exec sn "$BIN/supernode" -p 7777 -f >$TESTLOG_DIR/abuse-sn.log 2>&1 & SN=$!
sleep 1
ABUSE=$(ip netns exec e1 python3 -I "$S/abuse.py" 50)
kill -0 $SN 2>/dev/null; check "abuse: supernode alive" $?
check "abuse: malformed frame closes connection" $(echo "$ABUSE" | grep -q "closed by SN: True"; echo $?)
check "abuse: idle connections cleaned up"       $(echo "$ABUSE" | grep -q "200/200"; echo $?)
kill $SN 2>/dev/null; sleep 1; bash "$S/netsetup.sh" down

for f in clean impaired; do echo "--- $f"; cat $TESTLOG_DIR/$f/result.txt; done
exit $FAIL
