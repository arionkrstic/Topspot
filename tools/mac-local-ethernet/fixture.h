#ifndef TOPSPOT_MAC_LOCAL_ETHERNET_FIXTURE_H
#define TOPSPOT_MAC_LOCAL_ETHERNET_FIXTURE_H
#include <stddef.h>
#include <stdint.h>

/* Test-only, single-threaded, one endpoint, no host network IO. */
int fixture_init(void);
int fixture_input(const uint8_t *bytes, size_t count);
size_t fixture_take_udp(uint8_t *out, size_t capacity);
int fixture_reply_udp(const uint8_t *bytes, size_t count);
size_t fixture_take_link(uint8_t *out, size_t capacity);
#endif
