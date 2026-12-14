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

/* Backported from ntop/n2n's dev branch (src/n2n_port_mapping.c, which uses
 * MiniUPnPc and libnatpmp, (C) Thomas Bernard, BSD-3-Clause, see
 * thirdparty/), reworked for this fork:
 *
 * - runs inside the edge in a background thread instead of the separate
 *   n2n-portfwd tool, so nothing else needs to be started;
 * - maps only UDP (the edge receives peer traffic on UDP; it never listens on
 *   TCP, so a TCP mapping only exposed a port);
 * - uses a lease (NAT-PMP lifetime, UPnP lease duration) and renews it, so a
 *   mapping left behind by a crashed edge expires instead of staying forever;
 * - follows the edge when it re-opens its socket on another local port;
 * - bounds every wait so the edge's shutdown is not held up for long;
 * - warns when the router's WAN address is itself private (carrier-grade or
 *   double NAT), where a mapping on this router cannot help;
 * - updated to the current MiniUPnPc API (UPNP_GetValidIGD with WAN address). */

#include "n2n.h"
#include "n2n_port_mapping.h"

#ifdef N2N_PORT_MAPPING_AVAILABLE

#include "natpmp.h"
#include "miniupnpc.h"
#include "upnpcommands.h"
#include "upnperrors.h"

#ifndef WIN32
#include <arpa/inet.h>
#include <sys/select.h>
#endif


/* overridable at compile time, e.g. short lease and renewal for tests */
#ifndef PF_LEASE_SECS
#define PF_LEASE_SECS          3600  /* lease asked for                                */
#endif
#ifndef PF_RENEW_SECS
#define PF_RENEW_SECS          1200  /* renew well before the lease ends               */
#endif
#define PF_RETRY_MIN_SECS        60  /* first retry after a failure, doubled each time */
#define PF_RETRY_MAX_SECS      1800  /* ... up to this                                 */
#define PF_NATPMP_WAIT_MS      1000  /* longest wait for one NAT-PMP answer; a router  */
                                     /* on the LAN answers within milliseconds         */
#define PF_UPNP_DISCOVER_MS    2000  /* SSDP discovery time                            */
#define PF_DESCRIPTION    "n2n edge"

/* UPnP error codes (UPnP IGD WANIPConnection specification) */
#define UPNP_ERR_CONFLICT_IN_MAPPING     718
#define UPNP_ERR_ONLY_PERMANENT_LEASES   725

enum pf_method { PF_NONE = 0, PF_NATPMP, PF_UPNP };


struct n2n_port_fwd {
    /* shared with the edge's main thread, guarded by 'lock' */
#ifdef WIN32
    HANDLE             thread;
    CRITICAL_SECTION   lock;
#else
    pthread_t          thread;
    pthread_mutex_t    lock;
#endif
    uint16_t           wanted_port;      /* local UDP port the edge uses now   */
    int                stop;             /* set by n2n_port_fwd_stop()         */
    uint16_t           settled_port;     /* port whose first attempt finished  */
    int                settled_mapped;   /* ... and whether it got a mapping   */

    /* owned by the background thread */
    uint16_t           port;             /* port being mapped or tried         */
    int                mapped;           /* router confirmed a mapping         */
    enum pf_method     method;           /* method of the current mapping      */
    time_t             next_action;      /* time of next renewal or retry      */
    time_t             retry_secs;       /* current retry back-off             */
    int                reported_failure; /* failure already logged once        */

    int                have_igd;         /* UPnP: 'urls' and 'data' are valid  */
    struct UPNPUrls    urls;
    struct IGDdatas    data;
    char               lanaddr[64];
    int                upnp_permanent;   /* router accepts only leases of 0    */
};


/* ------------------------------------------------------------------------- */

static void pf_lock (n2n_port_fwd_t *pf) {
#ifdef WIN32
    EnterCriticalSection(&pf->lock);
#else
    pthread_mutex_lock(&pf->lock);
#endif
}

static void pf_unlock (n2n_port_fwd_t *pf) {
#ifdef WIN32
    LeaveCriticalSection(&pf->lock);
#else
    pthread_mutex_unlock(&pf->lock);
#endif
}

static void pf_sleep_ms (unsigned int ms) {
#ifdef WIN32
    Sleep(ms);
#else
    struct timespec ts;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (long)(ms % 1000) * 1000000L;
    nanosleep(&ts, NULL);
#endif
}

static int pf_should_stop (n2n_port_fwd_t *pf) {
    int stop;
    pf_lock(pf);
    stop = pf->stop;
    pf_unlock(pf);
    return stop;
}

/* an address in private, shared (carrier-grade NAT) or link-local space, given in network byte order */
static int pf_is_private_v4 (uint32_t addr_nbo) {

    uint32_t a = ntohl(addr_nbo);

    return ((a & 0xff000000) == 0x0a000000)   /* 10.0.0.0/8     */
        || ((a & 0xfff00000) == 0xac100000)   /* 172.16.0.0/12  */
        || ((a & 0xffff0000) == 0xc0a80000)   /* 192.168.0.0/16 */
        || ((a & 0xffc00000) == 0x64400000)   /* 100.64.0.0/10  */
        || ((a & 0xffff0000) == 0xa9fe0000)   /* 169.254.0.0/16 */
        || (a == 0);
}


/* ------------------------------------------------------------------------- */
/* NAT-PMP (RFC 6886)                                                         */

/* waits for the answer to the request just sent; 0 on success */
static int pf_natpmp_wait (natpmp_t *np, natpmpresp_t *resp) {

    struct timeval timeout, start, now;
    fd_set fds;
    long elapsed_ms, left_ms;
    int ret;

    gettimeofday(&start, NULL);

    do {
        gettimeofday(&now, NULL);
        elapsed_ms = (now.tv_sec - start.tv_sec) * 1000L + (now.tv_usec - start.tv_usec) / 1000L;
        left_ms = PF_NATPMP_WAIT_MS - elapsed_ms;
        if(left_ms <= 0)
            return -1;

        if(getnatpmprequesttimeout(np, &timeout) < 0)
            return -1;
        if((timeout.tv_sec * 1000L + timeout.tv_usec / 1000L) > left_ms) {
            timeout.tv_sec = left_ms / 1000;
            timeout.tv_usec = (left_ms % 1000) * 1000;
        }

#ifndef WIN32
        if((np->s < 0) || (np->s >= FD_SETSIZE))
            return -1;
#endif
        FD_ZERO(&fds);
        FD_SET(np->s, &fds);
        select(np->s + 1, &fds, NULL, NULL, &timeout);

        ret = readnatpmpresponseorretry(np, resp);
    } while(ret == NATPMP_TRYAGAIN);

    return (ret == 0) ? 0 : -1;
}

/* lifetime 0 removes the mapping; 0 on success */
static int pf_natpmp_request (n2n_port_fwd_t *pf, uint16_t port, uint32_t lifetime) {

    natpmp_t np;
    natpmpresp_t resp;
    struct in_addr public_addr;
    char public_buf[N2N_NETMASK_STR_SIZE];  /* inet_ntoa() shares one buffer between threads */
    char *public_str = "?";
    int have_public = 0;
    int ret = -1;

    if(initnatpmp(&np, 0, 0) < 0)
        return -1;

    /* the public address tells whether this router faces the internet; only asked when mapping.
     * no answer: the router does not speak NAT-PMP, do not wait for a second request */
    if(lifetime) {
        if((sendpublicaddressrequest(&np) < 0) || (pf_natpmp_wait(&np, &resp) != 0)
           || (resp.type != NATPMP_RESPTYPE_PUBLICADDRESS))
            goto out;
        public_addr = resp.pnu.publicaddress.addr;
        have_public = 1;
        public_str = intoa(ntohl(public_addr.s_addr), public_buf, sizeof(public_buf));
    }

    if(sendnewportmappingrequest(&np, NATPMP_PROTOCOL_UDP, port, port, lifetime) < 0)
        goto out;
    if(pf_natpmp_wait(&np, &resp) != 0)
        goto out;
    if(resp.type != NATPMP_RESPTYPE_UDPPORTMAPPING)
        goto out;

    ret = 0;
    if(lifetime) {
        if(!pf->mapped || (pf->method != PF_NATPMP)) {
            traceEvent(TRACE_NORMAL, "port mapping: NAT-PMP router forwards UDP %s:%u to local port %u (lifetime %us)",
                       public_str,
                       (unsigned int)resp.pnu.newportmapping.mappedpublicport,
                       (unsigned int)port,
                       (unsigned int)resp.pnu.newportmapping.lifetime);
            if(have_public && pf_is_private_v4(public_addr.s_addr))
                traceEvent(TRACE_WARNING, "port mapping: the router's own WAN address %s is private (carrier-grade or double NAT); "
                           "the mapping cannot be reached from the internet", public_str);
        } else {
            traceEvent(TRACE_DEBUG, "port mapping: NAT-PMP mapping of UDP port %u renewed", (unsigned int)port);
        }
    }

out:
    closenatpmp(&np);
    return ret;
}


/* ------------------------------------------------------------------------- */
/* UPnP IGD                                                                   */

static void pf_upnp_forget_igd (n2n_port_fwd_t *pf) {

    if(pf->have_igd) {
        FreeUPNPUrls(&pf->urls);
        pf->have_igd = 0;
    }
}

/* finds the internet gateway device once and keeps it; 0 on success */
static int pf_upnp_find_igd (n2n_port_fwd_t *pf) {

    struct UPNPDev *devlist;
    char wanaddr[64] = {'\0'};
    int error = 0;
    int ret;

    /* all searches go out at once and are answered within one wait (searchalltypes), instead of
     * upnpDiscover()'s one full wait per type, which takes three times as long if nobody answers */
    static const char * const igd_types[] = {
        "urn:schemas-upnp-org:device:InternetGatewayDevice:2",
        "urn:schemas-upnp-org:device:InternetGatewayDevice:1",
        "urn:schemas-upnp-org:service:WANIPConnection:2",
        "urn:schemas-upnp-org:service:WANIPConnection:1",
        "urn:schemas-upnp-org:service:WANPPPConnection:1",
        NULL
    };

    if(pf->have_igd)
        return 0;

    devlist = upnpDiscoverDevices(igd_types, PF_UPNP_DISCOVER_MS, NULL, NULL, UPNP_LOCAL_PORT_ANY, 0, 2, &error, 1);
    if(devlist == NULL)
        return -1;

    memset(&pf->urls, 0, sizeof(pf->urls));
    memset(&pf->data, 0, sizeof(pf->data));
    ret = UPNP_GetValidIGD(devlist, &pf->urls, &pf->data, pf->lanaddr, sizeof(pf->lanaddr), wanaddr, sizeof(wanaddr));
    freeUPNPDevlist(devlist);

    if(ret == UPNP_NO_IGD)
        return -1; /* urls not filled in */

    if((ret != UPNP_CONNECTED_IGD) && (ret != UPNP_PRIVATEIP_IGD)) {
        traceEvent(TRACE_DEBUG, "port mapping: UPnP device at %s is not a connected internet gateway (%d)",
                   pf->urls.controlURL ? pf->urls.controlURL : "?", ret);
        FreeUPNPUrls(&pf->urls);
        return -1;
    }

    pf->have_igd = 1;
    pf->upnp_permanent = 0;
    traceEvent(TRACE_INFO, "port mapping: UPnP internet gateway found, WAN address %s, local address %s",
               wanaddr[0] ? wanaddr : "?", pf->lanaddr);
    if(ret == UPNP_PRIVATEIP_IGD)
        traceEvent(TRACE_WARNING, "port mapping: the router's own WAN address %s is private (carrier-grade or double NAT); "
                   "the mapping cannot be reached from the internet", wanaddr[0] ? wanaddr : "?");

    return 0;
}

static int pf_upnp_add (n2n_port_fwd_t *pf, uint16_t port) {

    char port_str[6];
    char lease_str[12];
    int ret;

    if(pf_upnp_find_igd(pf) != 0)
        return -1;

    snprintf(port_str, sizeof(port_str), "%u", (unsigned int)port);
    snprintf(lease_str, sizeof(lease_str), "%u", pf->upnp_permanent ? 0 : PF_LEASE_SECS);

    ret = UPNP_AddPortMapping(pf->urls.controlURL, pf->data.first.servicetype,
                              port_str, port_str, pf->lanaddr, PF_DESCRIPTION, "UDP", NULL, lease_str);

    if((ret == UPNP_ERR_ONLY_PERMANENT_LEASES) && !pf->upnp_permanent) {
        /* older routers: the mapping then stays until removed (on exit, or by the next edge using this port) */
        pf->upnp_permanent = 1;
        ret = UPNP_AddPortMapping(pf->urls.controlURL, pf->data.first.servicetype,
                                  port_str, port_str, pf->lanaddr, PF_DESCRIPTION, "UDP", NULL, "0");
    }

    if(ret != UPNPCOMMAND_SUCCESS) {
        if(ret == UPNP_ERR_CONFLICT_IN_MAPPING)
            traceEvent(TRACE_WARNING, "port mapping: the router already forwards UDP port %u to another device; "
                       "choose another local port with -p", (unsigned int)port);
        else
            traceEvent(TRACE_DEBUG, "port mapping: UPnP AddPortMapping for UDP port %u failed: %d (%s)",
                       (unsigned int)port, ret, strupnperror(ret));
        pf_upnp_forget_igd(pf); /* rediscover next time, the router may have changed */
        return -1;
    }

    if(!pf->mapped || (pf->method != PF_UPNP)) {
        if(pf->upnp_permanent)
            traceEvent(TRACE_NORMAL, "port mapping: UPnP router forwards UDP port %u to %s:%u (permanent, the router refuses leases)",
                       (unsigned int)port, pf->lanaddr, (unsigned int)port);
        else
            traceEvent(TRACE_NORMAL, "port mapping: UPnP router forwards UDP port %u to %s:%u (lease %us)",
                       (unsigned int)port, pf->lanaddr, (unsigned int)port, (unsigned int)PF_LEASE_SECS);
    }
    else
        traceEvent(TRACE_DEBUG, "port mapping: UPnP mapping of UDP port %u renewed", (unsigned int)port);

    return 0;
}

static int pf_upnp_del (n2n_port_fwd_t *pf, uint16_t port) {

    char port_str[6];
    int ret;

    if(pf_upnp_find_igd(pf) != 0)
        return -1;

    snprintf(port_str, sizeof(port_str), "%u", (unsigned int)port);
    ret = UPNP_DeletePortMapping(pf->urls.controlURL, pf->data.first.servicetype, port_str, "UDP", NULL);

    return (ret == UPNPCOMMAND_SUCCESS) ? 0 : -1;
}


/* ------------------------------------------------------------------------- */

/* sets up or renews the mapping, preferring the method that worked last; 0 on success */
static int pf_map (n2n_port_fwd_t *pf, uint16_t port) {

    if((pf->method != PF_UPNP) && (pf_natpmp_request(pf, port, PF_LEASE_SECS) == 0)) {
        pf->method = PF_NATPMP;
        return 0;
    }
    if(pf_should_stop(pf))
        return -1;
    if(pf_upnp_add(pf, port) == 0) {
        pf->method = PF_UPNP;
        return 0;
    }
    if(pf_should_stop(pf))
        return -1;
    /* UPnP had worked before but no longer does: the router may now speak NAT-PMP */
    if((pf->method == PF_UPNP) && (pf_natpmp_request(pf, port, PF_LEASE_SECS) == 0)) {
        pf->method = PF_NATPMP;
        return 0;
    }

    pf->method = PF_NONE;
    return -1;
}

static void pf_unmap (n2n_port_fwd_t *pf) {

    int ret = -1;

    if(!pf->mapped)
        return;

    if(pf->method == PF_NATPMP)
        ret = pf_natpmp_request(pf, pf->port, 0);
    else if(pf->method == PF_UPNP)
        ret = pf_upnp_del(pf, pf->port);

    if(ret == 0)
        traceEvent(TRACE_NORMAL, "port mapping: removed forwarding of UDP port %u", (unsigned int)pf->port);
    else
        traceEvent(TRACE_INFO, "port mapping: could not remove forwarding of UDP port %u%s", (unsigned int)pf->port,
                   (pf->method == PF_UPNP && pf->upnp_permanent) ? "" : ", it expires with its lease");

    pf->mapped = 0;
}

/* n2n's N2N_THREAD_* macros give the Windows signature only for MSVC, not MinGW */
#ifdef WIN32
static DWORD WINAPI pf_thread (LPVOID p) {
#else
static void *pf_thread (void *p) {
#endif

    n2n_port_fwd_t *pf = (n2n_port_fwd_t*)p;
    uint16_t wanted;
    time_t now;

    while(!pf_should_stop(pf)) {
        pf_lock(pf);
        wanted = pf->wanted_port;
        pf_unlock(pf);

        now = time(NULL);

        if(wanted != pf->port) {
            pf_unmap(pf);
            pf->port = wanted;
            pf->next_action = now;
            pf->retry_secs = PF_RETRY_MIN_SECS;
        }

        if(pf->port && (now >= pf->next_action)) {
            int ok = (pf_map(pf, pf->port) == 0);

            pf_lock(pf);
            pf->settled_port = pf->port;
            pf->settled_mapped = ok;
            pf_unlock(pf);

            if(ok) {
                pf->mapped = 1;
                pf->reported_failure = 0;
                pf->retry_secs = PF_RETRY_MIN_SECS;
                pf->next_action = time(NULL) + PF_RENEW_SECS;
            } else if(!pf_should_stop(pf)) {
                /* a mapping that could not be renewed stays in the router until its lease ends */
                pf->mapped = 0;
                if(!pf->reported_failure) {
                    traceEvent(TRACE_NORMAL, "port mapping: no router on the local network answered NAT-PMP or UPnP "
                               "for UDP port %u; continuing without, retrying from time to time", (unsigned int)pf->port);
                    pf->reported_failure = 1;
                }
                pf->next_action = time(NULL) + pf->retry_secs;
                pf->retry_secs = (pf->retry_secs * 2 > PF_RETRY_MAX_SECS) ? PF_RETRY_MAX_SECS : pf->retry_secs * 2;
            }
        }

        pf_sleep_ms(500);
    }

    pf_unmap(pf);
    pf_upnp_forget_igd(pf);

#ifdef WIN32
    return 0;
#else
    return NULL;
#endif
}


/* ------------------------------------------------------------------------- */

n2n_port_fwd_t *n2n_port_fwd_start (void) {

    n2n_port_fwd_t *pf = (n2n_port_fwd_t*)calloc(1, sizeof(n2n_port_fwd_t));

    if(!pf)
        return NULL;

#ifdef WIN32
    InitializeCriticalSection(&pf->lock);
    pf->thread = CreateThread(NULL, 0, pf_thread, pf, 0, NULL);
    if(pf->thread == NULL) {
        DeleteCriticalSection(&pf->lock);
        free(pf);
        traceEvent(TRACE_WARNING, "port mapping: could not start its thread");
        return NULL;
    }
#else
    pthread_mutex_init(&pf->lock, NULL);
    if(pthread_create(&pf->thread, NULL, pf_thread, pf) != 0) {
        pthread_mutex_destroy(&pf->lock);
        free(pf);
        traceEvent(TRACE_WARNING, "port mapping: could not start its thread");
        return NULL;
    }
#endif

    return pf;
}


void n2n_port_fwd_set_port (n2n_port_fwd_t *pf, uint16_t port) {

    if(!pf)
        return;

    pf_lock(pf);
    pf->wanted_port = port;
    pf_unlock(pf);
}


int n2n_port_fwd_wait (n2n_port_fwd_t *pf, unsigned int max_ms) {

    unsigned int waited = 0;
    int settled = 0, mapped = 0;

    if(!pf)
        return 0;

    while(1) {
        pf_lock(pf);
        if(pf->wanted_port && (pf->settled_port == pf->wanted_port)) {
            settled = 1;
            mapped = pf->settled_mapped;
        }
        pf_unlock(pf);

        if(settled || (waited >= max_ms))
            break;
        pf_sleep_ms(50);
        waited += 50;
    }

    return mapped;
}


void n2n_port_fwd_stop (n2n_port_fwd_t *pf) {

    if(!pf)
        return;

    pf_lock(pf);
    pf->stop = 1;
    pf_unlock(pf);

#ifdef WIN32
    WaitForSingleObject(pf->thread, INFINITE);
    CloseHandle(pf->thread);
    DeleteCriticalSection(&pf->lock);
#else
    pthread_join(pf->thread, NULL);
    pthread_mutex_destroy(&pf->lock);
#endif

    free(pf);
}


#else /* port mapping not compiled in */


n2n_port_fwd_t *n2n_port_fwd_start (void) {

    return NULL;
}

void n2n_port_fwd_set_port (n2n_port_fwd_t *pf, uint16_t port) {
}

int n2n_port_fwd_wait (n2n_port_fwd_t *pf, unsigned int max_ms) {

    return 0;
}

void n2n_port_fwd_stop (n2n_port_fwd_t *pf) {
}


#endif /* N2N_PORT_MAPPING_AVAILABLE */
