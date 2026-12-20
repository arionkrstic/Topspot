/* Adapts only a documentation-address endpoint to unmodified lwIP, no sockets. */
#include "fixture.h"
#include <string.h>
#include "lwip/etharp.h"
#include "lwip/init.h"
#include "lwip/netif.h"
#include "lwip/pbuf.h"
#include "lwip/udp.h"
#include "netif/ethernet.h"

enum { frame_max = 1514, payload_max = 512, host_port = 51234, endpoint_port = 9000 };
static const uint8_t endpoint_mac[] = {2, 0, 0, 0, 0, 1};
static struct netif nic;
static struct udp_pcb *udp;
static ip_addr_t host, endpoint;
static uint8_t link_slot[frame_max], udp_slot[payload_max];
static size_t link_count, udp_count;
static int reply_allowed, initialized;

static err_t local_link_output(struct netif *netif, struct pbuf *p) {
    (void)netif;
    if (link_count || p->tot_len > sizeof link_slot) return ERR_BUF;
    if (pbuf_copy_partial(p, link_slot, p->tot_len, 0) != p->tot_len) return ERR_BUF;
    link_count = p->tot_len;
    return ERR_OK;
}

static err_t setup(struct netif *n) {
    n->name[0] = 'f'; n->name[1] = 'x';
    n->mtu = 1500;
    n->hwaddr_len = sizeof endpoint_mac;
    memcpy(n->hwaddr, endpoint_mac, sizeof endpoint_mac);
    n->flags = NETIF_FLAG_ETHERNET | NETIF_FLAG_ETHARP | NETIF_FLAG_BROADCAST;
    n->output = etharp_output;
    n->linkoutput = local_link_output;
    return ERR_OK;
}

static void recv_udp(void *ctx, struct udp_pcb *pcb, struct pbuf *p,
                     const ip_addr_t *source, u16_t port) {
    (void)ctx; (void)pcb;
    if (!udp_count && !reply_allowed && ip_addr_cmp(source, &host) && port == host_port &&
        p->tot_len > 0 && p->tot_len <= sizeof udp_slot &&
        pbuf_copy_partial(p, udp_slot, p->tot_len, 0) == p->tot_len) {
        udp_count = p->tot_len;
    }
    pbuf_free(p);
}

int fixture_init(void) {
    if (initialized) return 0;
    initialized = 1;
    lwip_init();
    IP_ADDR4(&endpoint, 192, 0, 2, 1);
    IP_ADDR4(&host, 192, 0, 2, 2);
    ip4_addr_t mask, gateway;
    IP4_ADDR(&mask, 255, 255, 255, 0);
    IP4_ADDR(&gateway, 0, 0, 0, 0);
    if (!netif_add(&nic, ip_2_ip4(&endpoint), &mask, &gateway, NULL, setup, ethernet_input))
        return 0;
    netif_set_link_up(&nic);
    netif_set_up(&nic);
    link_count = 0;  /* Keep setup's gratuitous ARP on the simulated Mac. */
    udp = udp_new();
    if (!udp || udp_bind(udp, &endpoint, endpoint_port) != ERR_OK) return 0;
    udp_bind_netif(udp, &nic);
    udp_recv(udp, recv_udp, NULL);
    return 1;
}

int fixture_input(const uint8_t *bytes, size_t count) {
    if (!udp || !bytes || count < 14 || count > frame_max) return 0;
    struct pbuf *received = pbuf_alloc(PBUF_RAW, (u16_t)count, PBUF_POOL);
    if (!received) return 0;
    if (pbuf_take(received, bytes, (u16_t)count) != ERR_OK) {
        pbuf_free(received);
        return 0;
    }
    /* ethernet_input owns/frees after successful input; netif callers free on error. */
    if (nic.input(received, &nic) != ERR_OK) {
        pbuf_free(received);
        return 0;
    }
    return 1;
}

size_t fixture_take_udp(uint8_t *out, size_t capacity) {
    if (!out || !udp_count || capacity < udp_count) return 0;
    const size_t n = udp_count;
    memcpy(out, udp_slot, n);
    udp_count = 0;
    reply_allowed = 1;
    return n;
}

int fixture_reply_udp(const uint8_t *bytes, size_t count) {
    if (!reply_allowed || !bytes || !count || count > payload_max || link_count) return 0;
    struct pbuf *p = pbuf_alloc(PBUF_TRANSPORT, (u16_t)count, PBUF_RAM);
    if (!p) return 0;
    const int okay = pbuf_take(p, bytes, (u16_t)count) == ERR_OK &&
        udp_sendto_if(udp, p, &host, host_port, &nic) == ERR_OK;
    pbuf_free(p);
    if (okay) reply_allowed = 0;
    return okay;
}

size_t fixture_take_link(uint8_t *out, size_t capacity) {
    if (!out || !link_count || capacity < link_count) return 0;
    const size_t n = link_count;
    memcpy(out, link_slot, n);
    link_count = 0;
    return n;
}
