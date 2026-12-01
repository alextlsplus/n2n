#!/bin/bash
# Test topology: supernode ns "sn" (10.99.0.1) and edge ns "e1"/"e2" (10.99.0.11/12)
# joined via bridge br99 in root ns. UDP from edges is blocked (simulates ISP blocking UDP).
# usage: netsetup.sh up | down
set -e
ACTION=$1
if [ "$ACTION" = "down" ]; then
  for n in sn e1 e2 e3; do ip netns del $n 2>/dev/null || true; done
  for l in v-sn v-e1 v-e2 v-e3; do ip link del $l 2>/dev/null || true; done
  ip link del br99 2>/dev/null || true
  exit 0
fi
ip link add br99 type bridge 2>/dev/null || true
ip link set br99 up
i=1
for n in sn e1 e2 e3; do
  ip netns add $n
  ip link add v-$n type veth peer name eth0 netns $n
  ip link set v-$n master br99 up
  case $n in sn) a=10.99.0.1;; e1) a=10.99.0.11;; e2) a=10.99.0.12;; e3) a=10.99.0.13;; esac
  ip -n $n addr add $a/24 dev eth0
  ip -n $n link set eth0 up
  ip -n $n link set lo up
  if [ $n != sn ]; then
    # block all UDP leaving/entering the "WAN" interface; loopback (mgmt port) stays open
    ip netns exec $n iptables -A OUTPUT -o eth0 -p udp -j DROP
    ip netns exec $n iptables -A INPUT  -i eth0 -p udp -j DROP
  fi
done
echo "topology up"
