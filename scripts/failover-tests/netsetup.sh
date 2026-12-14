#!/bin/bash
# Test topology for supernode failover, in network namespaces, joined by the
# bridge br0 in fo-hub:
#
#   fo-sn  10.98.0.1   two federated supernodes on one host, ports 7701 and 7702
#                      (as in deploy/step0: one supernode process per port)
#   fo-a   10.98.0.11  edge A
#   fo-b   10.98.0.12  edge B
#
# The tests make the supernode that edge A uses fail (stopped process, or its
# port blocked for edge A only) and measure how long edge A takes to move to
# the other one, and how long traffic relayed through the supernodes stops.
#
# usage: netsetup.sh up | down
set -e

NS="fo-hub fo-sn fo-a fo-b"

if [ "$1" = "down" ]; then
  for n in $NS; do ip netns del "$n" 2>/dev/null || true; done
  exit 0
fi

for n in $NS; do
  ip netns add "$n"
  ip -n "$n" link set lo up
done

ip -n fo-hub link add br0 type bridge
ip -n fo-hub link set br0 up

for pair in fo-sn:10.98.0.1 fo-a:10.98.0.11 fo-b:10.98.0.12; do
  n=${pair%%:*}; a=${pair#*:}
  ip link add eth0 netns "$n" type veth peer name "p-$n" netns fo-hub
  ip -n fo-hub link set "p-$n" master br0 up
  ip -n "$n" addr add "$a/24" dev eth0
  ip -n "$n" link set eth0 up
done

# an empty filter table in each namespace for the tests' blocking and loss rules
for n in fo-sn fo-a fo-b; do
  ip netns exec "$n" nft -f - <<'EOF'
table inet fotest {
  chain input  { type filter hook input  priority 0; policy accept; }
  chain output { type filter hook output priority 0; policy accept; }
}
EOF
done

echo "topology up"
