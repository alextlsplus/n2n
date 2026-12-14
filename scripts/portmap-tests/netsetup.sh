#!/bin/bash
# Test topology for router port mapping, in network namespaces:
#
#   pm-wan   "internet": bridge 11.0.0.1/24, the supernode listens here
#   pm-r1    home router A: WAN 11.0.0.11, LAN 192.168.1.1/24, a typical Linux
#            home router: masquerade that keeps the source port where it can,
#            accepts only replies (port-restricted); runs miniupnpd (NAT-PMP
#            and/or UPnP IGD) on its LAN side
#   pm-a     edge A: 192.168.1.2 behind pm-r1
#   pm-r2    home router B: WAN 11.0.0.12, LAN 192.168.2.1/24, symmetric NAT,
#            no port mapping service
#   pm-b     edge B: 192.168.2.2 behind pm-r2
#
# Router B does symmetric NAT (a random external port for each destination). A
# port-restricted NAT and a symmetric one cannot hole-punch: without a port
# mapping the edges stay relayed by the supernode. With a mapping on router A,
# edge B's packets to A's port get through and the edges go peer-to-peer.
# (miniupnpd forwards inbound traffic only; outbound, the edge keeps its port
# because router A's masquerade keeps source ports, as real home routers do.)
# 11.0.0.0/24 stands in for public addresses (it must not be a reserved range,
# or miniupnpd and miniupnpc treat the router as being behind another NAT); the
# namespaces are not connected to anything.
#
# usage: netsetup.sh up | down
set -e

NS="pm-wan pm-r1 pm-a pm-r2 pm-b"

if [ "$1" = "down" ]; then
  for n in $NS; do ip netns del "$n" 2>/dev/null || true; done
  exit 0
fi

for n in $NS; do
  ip netns add "$n"
  ip -n "$n" link set lo up
done

# internet
ip -n pm-wan link add br0 type bridge
ip -n pm-wan addr add 11.0.0.1/24 dev br0
ip -n pm-wan link set br0 up

# router <-> internet and router <-> its LAN
router () { # name wan_ip lan_net(x.y.z) lan_ns nat_flags
  local r=$1 wan_ip=$2 lan=$3 host=$4 nat_flags=$5
  ip link add wan0 netns "$r" type veth peer name "up-$r" netns pm-wan
  ip -n pm-wan link set "up-$r" master br0 up
  ip -n "$r" addr add "$wan_ip/24" dev wan0
  ip -n "$r" link set wan0 up

  ip link add lan0 netns "$r" type veth peer name eth0 netns "$host"
  ip -n "$r" addr add "$lan.1/24" dev lan0
  ip -n "$r" link set lan0 up
  ip -n "$host" addr add "$lan.2/24" dev eth0
  ip -n "$host" link set eth0 up
  ip -n "$host" route add default via "$lan.1"

  ip netns exec "$r" sysctl -qw net.ipv4.ip_forward=1
  # source NAT; priority 110, so that miniupnpd's own chains (priority 100) come first
  ip netns exec "$r" nft -f - <<EOF
table ip natlab {
  chain postrouting {
    type nat hook postrouting priority 110; policy accept;
    oifname "wan0" masquerade $nat_flags
  }
}
EOF
}

router pm-r1 11.0.0.11 192.168.1 pm-a ""                    # keeps source ports
router pm-r2 11.0.0.12 192.168.2 pm-b "random,fully-random"  # symmetric

echo "topology up"
