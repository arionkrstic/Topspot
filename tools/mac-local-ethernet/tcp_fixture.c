/* Stock lwIP handles the complete two-sided TCP handshake and data segments. */
#include "tcp_fixture.h"
#include <string.h>
#include "lwip/etharp.h"
#include "lwip/netif.h"
#include "lwip/pbuf.h"
#include "lwip/tcp.h"
#include "netif/ethernet.h"

enum { max_frame = 1514, max_payload = 256, queue_depth = 4, pump_budget = 48 };
enum { service = 0, host = 1, host_port = 51235, service_port = 443 };
struct frame { uint8_t bytes[max_frame]; u16_t length; };
struct adapter {
    struct netif netif;
    struct tcp_pcb *socket;
    struct frame queue[queue_depth];
    unsigned front, length, frame_count;
    uint8_t payload[max_payload];
    u16_t received;
};
static struct adapter adapters[2];
static ip_addr_t addresses[2];
static struct tcp_pcb *listener;
static int started;

static err_t link_output(struct netif *n, struct pbuf *p) {
    struct adapter *origin = n->state;
    if (origin->length >= queue_depth || p->tot_len > max_frame) return ERR_BUF;
    const unsigned tail = (origin->front + origin->length) % queue_depth;
    struct frame *slot = &origin->queue[tail];
    if (pbuf_copy_partial(p, slot->bytes, p->tot_len, 0) != p->tot_len) return ERR_BUF;
    slot->length = p->tot_len;
    if (slot->length > 34 && slot->bytes[12] == 8 && !slot->bytes[13] && slot->bytes[23] == 6)
        ++origin->frame_count;  /* Count just generated IPv4 TCP link frames. */
    ++origin->length;
    return ERR_OK;
}

static err_t setup_netif(struct netif *n) {
    const struct adapter *a = n->state;
    const int i = (a == &adapters[host]);
    n->name[0] = 't'; n->name[1] = i ? 'h' : 's';
    n->mtu = 1500;
    n->hwaddr_len = 6;
    memset(n->hwaddr, 0, 6);
    n->hwaddr[0] = 2;
    n->hwaddr[5] = (uint8_t)(i + 3);
    n->flags = NETIF_FLAG_ETHERNET | NETIF_FLAG_ETHARP | NETIF_FLAG_BROADCAST;
    n->output = etharp_output;
    n->linkoutput = link_output;
    return ERR_OK;
}

static int pump_link(void) {
    for (unsigned work = 0; work < pump_budget; ++work) {
        struct adapter *origin = adapters[host].length ? &adapters[host] : &adapters[service];
        if (!origin->length) return 1;
        const struct frame *slot = &origin->queue[origin->front];
        struct pbuf *p = pbuf_alloc(PBUF_RAW, slot->length, PBUF_POOL);
        if (!p) return 0;
        if (pbuf_take(p, slot->bytes, slot->length) != ERR_OK) {
            pbuf_free(p); return 0;
        }
        --origin->length;
        origin->front = (origin->front + 1) % queue_depth;
        struct adapter *peer = origin == &adapters[host] ? &adapters[service] : &adapters[host];
        if (peer->netif.input(p, &peer->netif) != ERR_OK) { pbuf_free(p); return 0; }
    }
    return 0; /* Don't run unboundedly even if the fixture wiring is wrong. */
}

static err_t consume(void *argument, struct tcp_pcb *pcb, struct pbuf *p, err_t err) {
    struct adapter *a = argument;
    if (!p || err != ERR_OK) return err;
    if (p->tot_len > max_payload - a->received) return ERR_MEM;
    if (pbuf_copy_partial(p, a->payload + a->received, p->tot_len, 0) != p->tot_len)
        return ERR_BUF;
    a->received += p->tot_len;
    tcp_recved(pcb, p->tot_len);
    pbuf_free(p);
    return ERR_OK;
}

static void retired(void *argument, err_t err) {
    (void)err;
    ((struct adapter *)argument)->socket = NULL;
}

static void attach(struct adapter *a, struct tcp_pcb *pcb) {
    a->socket = pcb;
    tcp_arg(pcb, a);
    tcp_err(pcb, retired);
    tcp_recv(pcb, consume);
    tcp_nagle_disable(pcb);
}

static err_t accepted(void *context, struct tcp_pcb *pcb, err_t err) {
    (void)context;
    if (err != ERR_OK || !pcb || adapters[service].socket ||
        pcb->remote_port != host_port || !ip_addr_cmp(&pcb->remote_ip, &addresses[host])) {
        if (pcb) tcp_abort(pcb);
        return ERR_ABRT;
    }
    attach(&adapters[service], pcb);
    return ERR_OK;
}

static err_t connected(void *context, struct tcp_pcb *pcb, err_t err) {
    (void)context;
    if (err != ERR_OK || !pcb) return err;
    attach(&adapters[host], pcb);
    return ERR_OK;
}

int tcp_fixture_start(void) {
    if (started) return 0;
    started = 1;
    IP_ADDR4(&addresses[service], 198, 51, 100, 1);
    IP_ADDR4(&addresses[host], 198, 51, 100, 2);
    ip4_addr_t mask, gateway;
    IP4_ADDR(&mask, 255, 255, 255, 0);
    IP4_ADDR(&gateway, 0, 0, 0, 0);
    for (int i = 0; i < 2; ++i) {
        struct adapter *a = &adapters[i];
        if (!netif_add(&a->netif, ip_2_ip4(&addresses[i]), &mask, &gateway, a, setup_netif, ethernet_input))
            return 0;
        netif_set_link_up(&a->netif);
        netif_set_up(&a->netif);
    }
    if (!pump_link()) return 0;
    struct tcp_pcb *passive = tcp_new(), *client = tcp_new();
    if (!passive || !client ||
        tcp_bind(passive, &addresses[service], service_port) != ERR_OK ||
        tcp_bind(client, &addresses[host], host_port) != ERR_OK) return 0;
    tcp_bind_netif(passive, &adapters[service].netif);
    tcp_bind_netif(client, &adapters[host].netif);
    listener = tcp_listen_with_backlog(passive, 1);
    if (!listener) return 0;
    tcp_accept(listener, accepted);
    return tcp_connect(client, &addresses[service], service_port, connected) == ERR_OK &&
        pump_link() && adapters[host].socket && adapters[service].socket;
}

int tcp_fixture_send(int from_host, const uint8_t *bytes, size_t length) {
    if (from_host < 0 || from_host > 1 || !bytes || !length || length > max_payload) return 0;
    struct adapter *a = &adapters[from_host];
    return a->socket && tcp_write(a->socket, bytes, (u16_t)length, TCP_WRITE_FLAG_COPY) == ERR_OK &&
        tcp_output(a->socket) == ERR_OK && pump_link();
}

size_t tcp_fixture_take(int at_host, uint8_t *out, size_t capacity) {
    if (at_host < 0 || at_host > 1 || !out) return 0;
    struct adapter *a = &adapters[at_host];
    if (capacity < a->received) return 0;
    const size_t n = a->received;
    memcpy(out, a->payload, n);
    a->received = 0;
    return n;
}

unsigned tcp_fixture_frames(int from_host) {
    return from_host < 0 || from_host > 1 ? 0 : adapters[from_host].frame_count;
}
