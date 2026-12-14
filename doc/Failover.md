# Supernode Failover (edge)

An edge given several supernodes (`-l` more than once, or learned from a
[federation](Federation.md)) moves to another one when the one it uses stops
working. This fork makes that take a few seconds instead of up to a minute or
more, in UDP and in TCP mode (`-S2`). Only the edge changed; the wire protocol
and the supernode are the same, so it works with any 3.0 supernode.

## How it works

- **Liveness check.** The edge notes every answer from its current supernode
  (REGISTER_SUPER_ACK, and PONG to a PING). Once the supernode has not answered
  for 2 s, the edge PINGs it, then once a second, two PINGs at a time after the
  first one so that random packet loss is not taken for a dead supernode. A
  supernode that answers costs one small PING every 2 s.
- **Dead after 6 s.** If the supernode the edge is registered with has not
  answered for 6 s, the edge gives up on it right away and registers with the
  next one. A stopped supernode, a blocked port and a broken path all look the
  same to the edge.
- **Registration retries.** An unanswered REGISTER_SUPER is repeated every
  second, three times, before the next supernode is tried (was every 2 s,
  and one attempt only in TCP mode). A PONG from the supernode while it is being
  retried shows it is there, and the edge keeps trying it.
- **TCP mode.** The liveness check runs through the TCP connection. When the
  supernode is gone, the edge closes the connection instead of waiting for TCP
  keepalive (about 60 s). A connection attempt now times out after 3 s (was 5 s).
- **Bug fix: a failed supernode could be chosen again.** The supernodes are
  sorted by a 64-bit selection value, and the comparison returned the difference
  truncated to an `int`, so the supernode just marked "bad" could sort first.
  With two supernodes this kept an edge on a stopped supernode indefinitely.

Edges still move between working supernodes every now and then, when the
periodic load comparison (every 30 s) prefers another one; that is unchanged.

## Measured

`scripts/failover-tests` runs two federated supernodes on one host (one per
port, as in `deploy/step0`) and two edges relayed through them, in network
namespaces. The supernode edge A uses is stopped (SIGSTOP) or its port is
blocked for edge A only (packets dropped). Measured: time until edge A is
registered with the other supernode, and the longest pause of a ping relayed
from edge A to edge B (5 per second).

Three runs of the new edge (ranges), and the edge before this change:

| scenario | before | after: switch | after: longest pause |
| --- | --- | --- | --- |
| UDP, supernode stopped | unreliable, see below | 4.6 to 5.6 s | 4.7 to 5.9 s |
| UDP, port blocked | unreliable, see below | 4.3 to 5.0 s | 4.3 to 5.3 s |
| TCP, supernode stopped | 10.7 to 18.0 s, pause 14 to 27 s | 4.3 to 4.5 s | 4.7 s |
| TCP, port blocked | 10.4 to 17.4 s, pause 10 to 18 s | 4.4 to 4.5 s | 4.5 to 4.7 s |

Before, in UDP mode, it depended on chance: because of the sort bug the edge
could choose the failed supernode again and once did not recover within 90 s,
while in another run its periodic load comparison happened to move it away
just in time, with no pause at all.

The switch takes 6 s after the last answer, so 4 to 6 s after the failure,
plus registering with the next supernode (a round trip). With 10% random loss
on the edge's link for 90 s, the edge never gave up on its supernode.

Run the tests (needs root, nftables, iproute2, python3):

```sh
sudo scripts/failover-tests/run.sh <directory with edge and supernode>
```

`MEASURE_ONLY=1` only reports the times, for measuring an older build.

## Tuning

The times are compile-time constants in `include/n2n_define.h`:
`N2N_EDGE_SN_PROBE_MS`, `N2N_EDGE_SN_PROBE_EVERY_MS`, `N2N_EDGE_SN_DEAD_MS`,
`N2N_EDGE_SN_RETRY_MS`, `N2N_EDGE_SUP_ATTEMPTS` and `N2N_TCP_CONNECT_TIMEOUT`.
A shorter dead time switches sooner but risks giving up on a supernode during a
short burst of loss.
