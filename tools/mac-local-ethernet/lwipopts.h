#ifndef TOPSPOT_FIXTURE_LWIPOPTS_H
#define TOPSPOT_FIXTURE_LWIPOPTS_H
/* Offline, IPv4-only, fixed-budget netif. Not a shipping configuration. */
#define NO_SYS 1
#define SYS_LIGHTWEIGHT_PROT 0
#define LWIP_DONT_PROVIDE_BYTEORDER_FUNCTIONS 1
#define LWIP_TIMERS 0
#define LWIP_SOCKET 0
#define LWIP_NETCONN 0
#define LWIP_IPV4 1
#define LWIP_IPV6 0
#define LWIP_UDP 1
#define LWIP_TCP 1
#define MEMP_NUM_TCP_PCB 2
#define MEMP_NUM_TCP_PCB_LISTEN 1
#define MEMP_NUM_TCP_SEG 8
#define TCP_MSS 512
#define TCP_WND (2 * TCP_MSS)
#define TCP_SND_BUF (2 * TCP_MSS)
#define LWIP_RAW 0
#define LWIP_ICMP 0
#define LWIP_ARP 1
#define LWIP_DHCP 0
#define LWIP_AUTOIP 0
#define LWIP_DNS 0
#define IP_FORWARD 0
#define IP_REASSEMBLY 0
#define IP_FRAG 0
#define ARP_QUEUEING 0
#define ARP_TABLE_SIZE 2
#define MEM_SIZE 8192
#define MEM_ALIGNMENT 8
#define MEMP_NUM_UDP_PCB 1
#define PBUF_POOL_SIZE 2
#define PBUF_POOL_BUFSIZE 1536
#define IP_DEFAULT_TTL 64
#endif
