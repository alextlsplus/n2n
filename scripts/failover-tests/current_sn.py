#!/usr/bin/env python3
"""Prints the port of the supernode the local edge is registered with, or "none".

usage: current_sn.py [management port]
Asks the edge's JSON management API ("r <tag> supernodes") on 127.0.0.1; the
current supernode has "current": 1 once registered (2 while it waits for an
answer, which counts as "none" here).
"""
import json
import socket
import sys

port = int(sys.argv[1]) if len(sys.argv) > 1 else 5644

s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(1.0)
s.sendto(b"r 9 supernodes\n", ("127.0.0.1", port))

result = "none"
try:
    while True:
        data, _ = s.recvfrom(4096)
        try:
            row = json.loads(data.decode(errors="replace"))
        except ValueError:
            continue
        if row.get("_type") == "end":
            break
        if row.get("_type") == "row" and row.get("current") == 1:
            result = row.get("sockaddr", "").rsplit(":", 1)[-1]
except socket.timeout:
    pass

print(result)
