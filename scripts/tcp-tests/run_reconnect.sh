#!/bin/bash
# proxy aborts every TCP connection after 15s; check tunnel keeps working (ping every 0.5s for 60s)
BIN=$1; LABEL=$2
S=$(dirname "$0"); OUT=${TESTLOG_DIR:-/tmp/n2n-testlogs}/$LABEL; mkdir -p $OUT; rm -f $OUT/*
bash $S/netsetup.sh down; bash $S/netsetup.sh up >/dev/null
ip netns exec sn $BIN/supernode -p 7777 -f -v >$OUT/sn.log 2>&1 & SN=$!
ip netns exec sn python3 -I $S/impair_proxy.py --listen 10.99.0.1:8443 --dest 10.99.0.1:7777 --delay 0.03 --kill-after 15 >$OUT/proxy.log 2>&1 & PX=$!
sleep 1
ip netns exec e1 $BIN/edge -c t -k k -a 192.168.200.1 -l 10.99.0.1:8443 -S2 -f -v >$OUT/e1.log 2>&1 & E1=$!
ip netns exec e2 $BIN/edge -c t -k k -a 192.168.200.2 -l 10.99.0.1:8443 -S2 -f -v >$OUT/e2.log 2>&1 & E2=$!
sleep 6
ip netns exec e1 ping -c 120 -i 0.5 -W 1 192.168.200.2 > $OUT/ping.txt 2>&1
echo "$LABEL: $(grep -oE '[0-9]+ received, [0-9.]+% packet loss' $OUT/ping.txt)  e1 alive: $(kill -0 $E1 2>/dev/null && echo yes || echo NO)"
kill $E1 $E2 $PX $SN 2>/dev/null; sleep 1; bash $S/netsetup.sh down
