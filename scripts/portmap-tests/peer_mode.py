#!/usr/bin/env python3
"""Prints how the local edge reaches a peer: "p2p", "pSp" (via supernode) or "none".

usage: peer_mode.py <peer MAC address> [management port]
Asks the edge's JSON management API ("r <tag> edges") on 127.0.0.1. The peer
is found by MAC: an entry made from a peer's direct packet may not carry its
overlay IP address yet.
"""
import json
import socket
import sys

peer = sys.argv[1].upper()
port = int(sys.argv[2]) if len(sys.argv) > 2 else 5644

s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(1.0)
s.sendto(b"r 7 edges\n", ("127.0.0.1", port))

mode = "none"
try:
    while True:
        data, _ = s.recvfrom(4096)
        try:
            row = json.loads(data.decode(errors="replace"))
        except ValueError:
            continue
        if row.get("_type") == "end":
            break
        if row.get("_type") == "row" and row.get("macaddr", "").upper() == peer:
            # a peer can be listed as pending and known at once; known (p2p) wins
            if mode != "p2p":
                mode = row.get("mode", "none")
except socket.timeout:
    pass

print(mode)
