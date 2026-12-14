# Router Port Mapping

Behind a home router, an edge reaches other edges directly (peer-to-peer) only if
the routers on both sides let the packets through. When one side is a
"symmetric" NAT, which picks a new external port for every destination (common
with mobile carriers and some firewalls), hole punching fails and traffic goes
through the supernode.

The edge therefore asks the router on its local network to forward its UDP port:

1. NAT-PMP (RFC 6886; most Apple routers, many OpenWrt and *BSD routers);
2. if that does not answer, UPnP IGD (most consumer routers, often to be enabled
   in the router's settings).

With the port forwarded, packets that other edges send to it get through, even
from behind a symmetric NAT, and the edges talk peer-to-peer.

## Usage

Nothing to configure, it is on by default:

```
edge -c mynet -k secret -a 10.0.0.1 -l sn.example.com:7777
```

```
port mapping: NAT-PMP router forwards UDP 203.0.113.7:51820 to local port 51820 (lifetime 3600s)
```

or

```
port mapping: UPnP router forwards UDP port 51820 to 192.168.1.20:51820 (lease 3600s)
```

- `--no-port-forwarding` turns it off (also as a line in an edge `.conf` file).
- It is off anyway with `-S1` (no peer-to-peer) and `-S2` (TCP to the supernode),
  where it cannot help.
- Give the edge a fixed local port with `-p <port>` if you like the mapping to
  stay the same across restarts. Without `-p` the operating system picks a port
  and the mapping follows it.
- If no router answers, the edge says so once and carries on as before; it asks
  again from time to time (after 1 minute, then less and less often, at most
  every 30 minutes).

## Behaviour

- Only the UDP port the edge uses is forwarded (no TCP port is opened).
- The mapping has a lease of one hour and is renewed every 20 minutes. A mapping
  left behind by an edge that crashed or lost power expires on its own. Routers
  that only accept permanent UPnP mappings get one, which the edge removes when it
  stops.
- The edge removes the mapping when it stops (SIGTERM, Ctrl-C).
- If the edge re-opens its socket on another port, the mapping moves with it.
- At start, the edge waits for the first answer from the router (at most
  4 seconds; 2 to 3 seconds when no router answers) before it registers with the
  supernode. Otherwise a peer could learn the edge's address and send to it before
  the router forwards the port; the router would then keep treating that peer's
  packets as unrelated traffic for as long as the peer keeps sending.
- The router's own WAN address is checked: if it is private (carrier-grade NAT,
  or a second router in front), the edge warns that the mapping cannot be reached
  from the internet.
- If the router already forwards the port to another device, the edge says so;
  choose another port with `-p`.

## Limits

- It helps only if the router keeps the edge's source port on outgoing traffic,
  as typical home routers do (Linux, OpenWrt, most consumer routers). A router
  that changes source ports on its own (symmetric NAT on the edge's side) and also
  offers UPnP is rare; there the mapping does not help, because peers learn the
  changed port from the supernode.
- PCP (RFC 6887, the successor of NAT-PMP) is not used; most routers that speak
  PCP also answer NAT-PMP.
- IPv4 only.

## Implementation

- `src/n2n_port_mapping.c`, a background thread in the edge, backported from
  ntop/n2n's `dev` branch (there a separate `n2n-portfwd` tool) and reworked as
  described above.
- miniupnpc and libnatpmp are compiled in from `thirdparty/` (BSD-3-Clause, see
  `thirdparty/README.md`); no system libraries are needed.
- Build options: `./configure --disable-port-forwarding`, or CMake
  `-DN2N_OPTION_USE_PORT_MAPPING=OFF`.
- Tests: `scripts/portmap-tests/run.sh` runs real miniupnpd routers in network
  namespaces: an edge behind a typical home router and one behind a symmetric NAT
  stay relayed without a mapping and go peer-to-peer with a NAT-PMP or UPnP
  mapping, the mapping is removed on exit, and an edge without any router service
  carries on through the supernode. CI runs it on every push.
