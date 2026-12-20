#ifndef TOPSPOT_OFFLINE_TCP_FIXTURE_H
#define TOPSPOT_OFFLINE_TCP_FIXTURE_H
#include <stddef.h>
#include <stdint.h>

/* Two fixed, serial lwIP Ethernet netifs in one test process. No sockets. */
int tcp_fixture_start(void);  /* Call after the UDP test has initialized lwIP. */
int tcp_fixture_send(int from_host, const uint8_t *bytes, size_t length);
size_t tcp_fixture_take(int at_host, uint8_t *out, size_t capacity);
unsigned tcp_fixture_frames(int from_host);
#endif
