/**
 * (C) 2007-22 - ntop.org and contributors
 *
 * This program is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; if not see see <http://www.gnu.org/licenses/>
 *
 */

/* Router port mapping for the edge's UDP port (NAT-PMP, then UPnP IGD).
 *
 * A background thread asks the router on the local network to forward the
 * edge's local UDP port, keeps the mapping alive and removes it when the edge
 * stops. With a mapping in place, the router forwards packets that other edges
 * send to that port, which lets peer-to-peer connections succeed behind NATs
 * that would otherwise only allow relaying through the supernode.
 *
 * Built only when N2N_HAVE_PORT_MAPPING is defined (miniupnpc and libnatpmp
 * from thirdparty/ compiled in) and threads are available; otherwise every
 * function is a no-op and n2n_port_fwd_start() returns NULL. */

#ifndef _N2N_PORT_MAPPING_H_
#define _N2N_PORT_MAPPING_H_

#include <stdint.h>

#if defined(N2N_HAVE_PORT_MAPPING) && (defined(WIN32) || defined(HAVE_PTHREAD))
#define N2N_PORT_MAPPING_AVAILABLE 1
#endif

typedef struct n2n_port_fwd n2n_port_fwd_t;

/* starts the background thread; returns NULL if port mapping is not available */
n2n_port_fwd_t *n2n_port_fwd_start (void);

/* tells the thread which local UDP port the edge currently uses (0: none);
 * a change moves the mapping to the new port; safe to call with NULL */
void n2n_port_fwd_set_port (n2n_port_fwd_t *pf, uint16_t port);

/* waits until the first attempt to map the current port has finished, at most
 * max_ms; returns 1 if the router forwards the port. Used before the edge
 * registers: a peer that learns the edge's address and sends to it before the
 * router forwards the port leaves a connection entry in the router that
 * bypasses the later forwarding for as long as the peer keeps sending. */
int n2n_port_fwd_wait (n2n_port_fwd_t *pf, unsigned int max_ms);

/* stops the thread, removes the mapping from the router and frees pf;
 * may take a few seconds if the router is slow to answer; safe with NULL */
void n2n_port_fwd_stop (n2n_port_fwd_t *pf);

#endif // _N2N_PORT_MAPPING_H_
