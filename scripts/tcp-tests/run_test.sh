#!/bin/bash
# usage: run_test.sh <bindir> <label> [netem args...]
# Runs: TCP-mode edges e1,e2 via supernode in ns sn, UDP blocked.
# Tests: ping, iperf3 TCP both ways, parallel streams, supernode restart recovery.
BIN=$1; LABEL=$2; shift 2
S=$(dirname "$0")
OUT=${TESTLOG_DIR:-/tmp/n2n-testlogs}/$LABEL; mkdir -p $OUT; rm -f $OUT/*
bash $S/netsetup.sh down; bash $S/netsetup.sh up >/dev/null
SNADDR=10.99.0.1:7777
if [ -n "$*" ]; then
  ip netns exec sn python3 -I $S/impair_proxy.py --listen 10.99.0.1:8443 --dest 10.99.0.1:7777 "$@" >$OUT/proxy.log 2>&1 &
  PROXY=$!; SNADDR=10.99.0.1:8443; sleep 1
fi
KEY=testkey123
start_sn() { ip netns exec sn $BIN/supernode -p 7777 -f -v -v >>$OUT/sn.log 2>&1 & echo $! > $OUT/sn.pid; }
start_sn; sleep 1
ip netns exec e1 $BIN/edge -c tcptest -k $KEY -a 192.168.200.1 -l $SNADDR -S2 -f -v -v -d n2n0 >$OUT/e1.log 2>&1 &
E1=$!
ip netns exec e2 $BIN/edge -c tcptest -k $KEY -a 192.168.200.2 -l $SNADDR -S2 -f -v -v -d n2n0 >$OUT/e2.log 2>&1 &
E2=$!
sleep 8
res() { printf "%-34s %s\n" "$1" "$2" | tee -a $OUT/result.txt; }
P=$(ip netns exec e1 ping -c 10 -i 0.2 -W 2 192.168.200.2 2>&1 | grep -oE '[0-9]+% packet loss')
res "ping e1->e2" "${P:-FAIL}"
ip netns exec e2 iperf3 -s -D >/dev/null 2>&1; sleep 0.5
T=$(timeout 40 ip netns exec e1 iperf3 -c 192.168.200.2 -t 8 -J 2>/dev/null | python3 -c 'import json,sys
try:
 d=json.load(sys.stdin); print("%.1f Mbit/s"%(d["end"]["sum_received"]["bits_per_second"]/1e6))
except Exception: print("FAIL")')
res "iperf3 e1->e2 (1 stream)" "$T"
T=$(timeout 40 ip netns exec e1 iperf3 -c 192.168.200.2 -t 8 -P 8 -J 2>/dev/null | python3 -c 'import json,sys
try:
 d=json.load(sys.stdin); print("%.1f Mbit/s"%(d["end"]["sum_received"]["bits_per_second"]/1e6))
except Exception: print("FAIL")')
res "iperf3 e1->e2 (8 streams)" "$T"
# what e1's edge was handed: the TAP device's transmit counter (iperf3's own summary needs its
# control connection, through the same flooded tunnel, and is often lost on a slow link)
tapbytes() { ip netns exec e1 cat /sys/class/net/n2n0/statistics/tx_bytes 2>/dev/null || echo 0; }
B0=$(tapbytes)
T=$(timeout 40 ip netns exec e1 iperf3 -c 192.168.200.2 -t 8 -u -b 400M -l 1300 -J 2>/dev/null | python3 -c 'import json,sys
try:
 d=json.load(sys.stdin); s=d["end"]["sum"]; print("%.1f Mbit/s recv, loss %.1f%%"%(s["bits_per_second"]/1e6*(100-s["lost_percent"])/100, s["lost_percent"]))
except Exception: print("FAIL")')
res "inner UDP flood 400M (overload)" "$T"
res "flood handed to the edge" "$(( ($(tapbytes) - B0) / 1000000 )) MB"
# queues (proxy, socket buffers) need to drain after overload: measure the time until the
# tunnel answers again (up to 60 s), then the loss
REC=60
for i in $(seq 1 60); do
  ip netns exec e1 ping -c 1 -W 1 192.168.200.2 >/dev/null 2>&1 && { REC=$i; break; }
done
res "recovery after overload" "${REC}s"
P=$(ip netns exec e1 ping -c 10 -i 0.2 -W 2 192.168.200.2 2>&1 | grep -oE '[0-9]+% packet loss')
res "ping after overload" "${P:-FAIL}"
# supernode restart
kill "$(cat "$OUT/sn.pid")"; sleep 3; start_sn
sleep 20
P=$(ip netns exec e1 ping -c 10 -i 0.2 -W 2 192.168.200.2 2>&1 | grep -oE '[0-9]+% packet loss')
res "ping 20s after SN restart" "${P:-FAIL}"
# both edges (pgrep would be happy with either one)
kill -0 $E1 2>/dev/null && kill -0 $E2 2>/dev/null && res "edges alive" yes || res "edges alive" NO
res "SN cpu% (top)" "$(top -b -n1 -p "$(cat "$OUT/sn.pid")" | tail -1 | awk '{print $9}')"
kill "$E1" "$E2" ${PROXY:+"$PROXY"} "$(cat "$OUT/sn.pid")" 2>/dev/null; sleep 1; pkill -f iperf3
bash $S/netsetup.sh down
