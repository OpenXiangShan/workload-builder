#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <rte_eal.h>
#include <rte_mbuf.h>
#include <rte_ring.h>
#include <rte_ether.h>
#include <rte_ip4.h>
#include <rte_udp.h>

enum { BURST = 32, STOCK = 4096, WARMUP = 1024, BATCHES = 65536 };
static uint64_t flows[65536];

static void prepare(struct rte_mbuf *m, unsigned id)
{
    unsigned len = 64 + 64 * (id % 3);
    struct rte_ether_hdr *eth = (void *)rte_pktmbuf_append(m, len);
    if (!eth) {
        rte_exit(1, "short buffer\n");
    }
    memset(eth, 0, len);
    eth->ether_type = rte_cpu_to_be_16(RTE_ETHER_TYPE_IPV4);
    eth->src_addr.addr_bytes[0] = 2;
    eth->dst_addr.addr_bytes[0] = 4;
    struct rte_ipv4_hdr *ip = (void *)(eth + 1);
    ip->version_ihl = 0x45;
    ip->time_to_live = 64;
    ip->next_proto_id = IPPROTO_UDP;
    ip->src_addr = rte_cpu_to_be_32(0x0a000001 + id);
    ip->dst_addr = rte_cpu_to_be_32(0xc0000201 + id % 240);
    ip->total_length = rte_cpu_to_be_16(len - sizeof(*eth));
    ip->hdr_checksum = rte_ipv4_cksum(ip);
    struct rte_udp_hdr *udp = (void *)(ip + 1);
    udp->src_port = rte_cpu_to_be_16(1024 + id);
    udp->dst_port = rte_cpu_to_be_16(9000 + id % 16);
    udp->dgram_len = rte_cpu_to_be_16(len - sizeof(*eth) - sizeof(*ip));
}

__attribute__((noinline))
static uint64_t forward_burst(struct rte_mbuf **pkts, unsigned batch)
{
    uint64_t sum = 0;
    for (unsigned j = 0; j < BURST; j++) {
        struct rte_ether_hdr *eth = rte_pktmbuf_mtod(pkts[j], struct rte_ether_hdr *);
        struct rte_ipv4_hdr *ip = (void *)(eth + 1);
        struct rte_udp_hdr *udp = (void *)(ip + 1);
        if (eth->ether_type != rte_cpu_to_be_16(RTE_ETHER_TYPE_IPV4) ||
            ip->version_ihl != 0x45 || ip->next_proto_id != IPPROTO_UDP ||
            rte_ipv4_cksum(ip) != 0 || !ip->time_to_live) {
            rte_exit(1, "bad packet\n");
        }
        uint32_t h = rte_be_to_cpu_32(ip->src_addr) * 2654435761u ^
                     rte_be_to_cpu_32(ip->dst_addr) ^ rte_be_to_cpu_16(udp->dst_port);
        uint64_t bytes = (flows[h >> 16] += pkts[j]->pkt_len);
        eth->src_addr.addr_bytes[5] = eth->dst_addr.addr_bytes[5];
        eth->dst_addr.addr_bytes[5] = h & 63;
        ip->time_to_live = ip->time_to_live == 1 ? 64 : ip->time_to_live - 1;
        ip->packet_id = rte_cpu_to_be_16(batch);
        ip->hdr_checksum = 0;
        ip->hdr_checksum = rte_ipv4_cksum(ip);
        /* Alternate forwarding with and without software UDP checksum work. */
        if ((batch / 4096) % 2) {
            udp->dgram_cksum = 0;
            udp->dgram_cksum = rte_ipv4_udptcp_cksum(ip, udp);
        }
        sum += bytes ^ ip->hdr_checksum ^ udp->dgram_cksum;
    }
    return sum;
}

int main(int argc, char **argv)
{
    struct rte_mbuf *pkts[BURST];
    uint64_t digest = 0, bytes = 0;

    if (rte_eal_init(argc, argv) < 0 || rte_lcore_count() != 1 || rte_lcore_id() != 0) {
        rte_exit(1, "expected only lcore 0\n");
    }
    struct rte_mempool *pool = rte_pktmbuf_pool_create(
        "pool", 2 * STOCK - 1, 0, 0, RTE_MBUF_DEFAULT_BUF_SIZE, SOCKET_ID_ANY);
    struct rte_ring *ring = rte_ring_create(
        "loop", 2 * STOCK, SOCKET_ID_ANY, RING_F_SP_ENQ | RING_F_SC_DEQ);
    if (!pool || !ring) {
        rte_exit(1, "cannot allocate pool or ring\n");
    }
    for (unsigned i = 0; i < STOCK; i++) {
        struct rte_mbuf *m = rte_pktmbuf_alloc(pool);
        if (!m) {
            rte_exit(1, "cannot allocate packet\n");
        }
        prepare(m, i);
        if (rte_ring_enqueue(ring, m)) {
            rte_exit(1, "cannot populate ring\n");
        }
    }

    for (unsigned i = 0; i < WARMUP + BATCHES; i++) {
        if (i == WARMUP) {
            memset(flows, 0, sizeof(flows));
            digest = 0;
            printf("lcore=0 ready stock=%u preheat=%u\n", rte_ring_count(ring), i * BURST);
            fflush(stdout);
            asm volatile("li a0, 257; .word 0x0005006b" ::: "a0", "memory");
        }
        if (rte_ring_dequeue_bulk(ring, (void **)pkts, BURST, NULL) != BURST) {
            rte_exit(1, "short dequeue\n");
        }
        digest += forward_burst(pkts, i);
        if (rte_ring_enqueue_bulk(ring, (void **)pkts, BURST, NULL) != BURST) {
            rte_exit(1, "short enqueue\n");
        }
    }

    for (unsigned i = 0; i < RTE_DIM(flows); i++) {
        bytes += flows[i];
    }
    printf("rx=tx=%u bytes=%lu digest=%lx stock=%u\n",
           BATCHES * BURST, bytes, digest, rte_ring_count(ring));
    return bytes != 268402688 || digest != 0x1395895838 || rte_ring_count(ring) != STOCK;
}
