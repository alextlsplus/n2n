# TCP Mode

Some networks drop UDP at their border. For those, an edge can connect to its supernode
through TCP instead:

```
supernode -p 443                      # listens on UDP 443 and TCP 443 at the same time
edge -c mynet -k secret -l sn.example.com:443 -S2
```

- `-S2` implies supernode-only operation (no peer-to-peer): all traffic of that edge is relayed
  by the supernode through the TCP connection. Edges using TCP and edges using UDP can be
  members of the same community.
- Available on Linux, macOS, BSD and Windows (edge and supernode).
- Choose a port that the restrictive network lets pass, typically TCP 443 or 80. The traffic
  is the regular (encrypted) n2n protocol, not TLS/HTTP; deep packet inspection may still
  identify it.
- Tunnelling TCP inside TCP suffers on lossy links (retransmissions on two layers); prefer UDP
  wherever it works.

## Framing

Each n2n packet is sent as a frame: a 16 bit big endian length followed by the packet. Empty
frames or frames larger than `N2N_PKT_BUF_SIZE` are protocol violations, the receiver closes
the connection.

## Behaviour

- All TCP sockets are non-blocking. A frame that is only partially accepted by the kernel is
  kept and completed before anything else is sent, so the stream never de-synchronizes.
  A frame that finds the send buffer full is dropped, just as a UDP datagram would be lost on a
  congested link. One slow edge can therefore never stall the supernode.
- The edge connects asynchronously (`N2N_TCP_CONNECT_TIMEOUT`, 5 s) and registers as soon as
  the connection is established. A lost connection is re-established immediately; with several
  supernodes (`-l` multiple times) the next one is tried.
- TCP keepalive is enabled on both sides (30 s idle, 3 probes every 10 s) to detect connections
  silently lost, e.g. due to NAT state expiry.
- The supernode closes connections that do not deliver a complete packet within 30 s
  (`N2N_TCP_HANDSHAKE_TIMEOUT`) or stay silent for 300 s (`N2N_TCP_IDLE_TIMEOUT`), and
  connections violating the framing. Connections beyond the `select()` limit are accepted and
  closed immediately.
- On Windows, the tap reading thread and the main thread share the connection; a critical
  section keeps their frames from interleaving.
