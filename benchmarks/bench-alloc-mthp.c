#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

static inline uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static inline uint64_t xorshift64(uint64_t *s) {
    uint64_t x = *s;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    *s = x;
    return x;
}

/* ---------------- Part A: Multi-threaded allocator churn ---------------- */

struct worker_arg {
    int id;
    int iters;
    uint64_t checksum;
};

#define RING_SZ 2048

static void *alloc_worker(void *arg) {
    struct worker_arg *w = (struct worker_arg *)arg;
    uint64_t rng = 0x9e3779b97f4a7c15ULL ^ (uint64_t)(w->id + 1) * 0xbf58476d1ce4e5b9ULL;
    void *ring[RING_SZ] = {0};
    uint64_t sum = 0;

    for (int i = 0; i < w->iters; i++) {
        int slot = i & (RING_SZ - 1);
        if (ring[slot]) {
            sum += ((volatile uint8_t *)ring[slot])[0];
            free(ring[slot]);
        }
        uint64_t r = xorshift64(&rng);
        /* Mix of small (24B-256B), medium (512B-4KB), and occasional 16KB-64KB */
        size_t sz;
        unsigned bucket = r & 31;
        if (bucket < 22)
            sz = 24 + (r >> 8) % 232;
        else if (bucket < 30)
            sz = 512 + (r >> 8) % 3584;
        else
            sz = 16384 + (r >> 8) % 49152;

        uint8_t *p = (uint8_t *)malloc(sz);
        if (!p) abort();
        p[0] = (uint8_t)(i ^ w->id);
        p[sz - 1] = (uint8_t)(r);
        if (sz >= 4096) p[sz / 2] = (uint8_t)(r >> 16);
        ring[slot] = p;
    }

    for (int i = 0; i < RING_SZ; i++) {
        if (ring[i]) {
            sum += ((volatile uint8_t *)ring[i])[0];
            free(ring[i]);
        }
    }
    w->checksum = sum;
    return NULL;
}

static int run_alloc_bench(int nthreads, int iters) {
    struct rusage ru0, ru1;
    getrusage(RUSAGE_SELF, &ru0);
    uint64_t t0 = now_ns();

    pthread_t th[16];
    struct worker_arg args[16];
    if (nthreads > 16) nthreads = 16;

    for (int i = 0; i < nthreads; i++) {
        args[i].id = i;
        args[i].iters = iters;
        args[i].checksum = 0;
        if (pthread_create(&th[i], NULL, alloc_worker, &args[i]) != 0) {
            perror("pthread_create");
            return 1;
        }
    }

    uint64_t total_chk = 0;
    for (int i = 0; i < nthreads; i++) {
        pthread_join(th[i], NULL);
        total_chk += args[i].checksum;
    }

    uint64_t t1 = now_ns();
    getrusage(RUSAGE_SELF, &ru1);

    double ms = (double)(t1 - t0) / 1e6;
    double total_ops = (double)nthreads * (double)iters;
    double mops = (total_ops / ((double)(t1 - t0) / 1e9)) / 1e6;
    long minflt = ru1.ru_minflt - ru0.ru_minflt;

    printf("alloc_mt: time_ms=%.2f mops_s=%.2f minflt=%ld maxrss_kib=%ld chk=%llu\n",
           ms, mops, minflt, ru1.ru_maxrss, (unsigned long long)(total_chk & 0xff));
    return 0;
}

/* ---------------- Part B: mTHP vs 4KB TLB + fault benchmark ---------------- */

static int run_mthp_bench(const char *mode, size_t mb, int hops) {
    size_t sz = mb * 1024ULL * 1024ULL;
    size_t n_nodes = sz / 64; /* 64-byte cacheline nodes */

    /* Align to 2 MiB so kernel can allocate any mTHP order (64K, 128K, 2M) */
    size_t map_sz = sz + (2ULL << 20);
    uint8_t *raw = (uint8_t *)mmap(NULL, map_sz, PROT_READ | PROT_WRITE,
                                   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (raw == MAP_FAILED) {
        perror("mmap");
        return 1;
    }
    uintptr_t aligned_addr = ((uintptr_t)raw + ((2ULL << 20) - 1)) & ~((uintptr_t)(2ULL << 20) - 1);
    uint64_t *buf = (uint64_t *)aligned_addr;

    if (strcmp(mode, "nohuge") == 0) {
        madvise(buf, sz, MADV_NOHUGEPAGE);
    } else if (strcmp(mode, "huge") == 0) {
        madvise(buf, sz, MADV_HUGEPAGE);
    }

    struct rusage ru0, ru1;
    getrusage(RUSAGE_SELF, &ru0);
    uint64_t t0 = now_ns();

    /* Touch every 4 KiB page and build a strided pseudo-random pointer chase
       across all cachelines to stress dTLB heavily */
    uint64_t stride = 104729; /* prime, coprime with power-of-2 n_nodes */
    for (size_t i = 0; i < n_nodes; i++) {
        size_t next = (i + stride) & (n_nodes - 1);
        buf[i * 8] = (uint64_t)next;
    }

    uint64_t t1 = now_ns();
    getrusage(RUSAGE_SELF, &ru1);

    /* Random-stride pointer chase (pure dTLB + DRAM latency test) */
    uint64_t t2 = now_ns();
    uint64_t cur = 0;
    for (int i = 0; i < hops; i++) {
        cur = buf[cur * 8];
    }
    uint64_t t3 = now_ns();

    double fault_ms = (double)(t1 - t0) / 1e6;
    double ns_per_hop = (double)(t3 - t2) / (double)hops;
    long minflt = ru1.ru_minflt - ru0.ru_minflt;

    printf("mthp(%s,%zuMiB): fault_ms=%.2f minflt=%ld chase_ns_per_hop=%.2f sink=%llu\n",
           mode, mb, fault_ms, minflt, ns_per_hop, (unsigned long long)cur);

    munmap(raw, map_sz);
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "Usage: %s alloc [threads] [iters] | mthp [nohuge|default|huge] [mb] [hops]\n", argv[0]);
        return 1;
    }
    if (strcmp(argv[1], "alloc") == 0) {
        int th = argc > 2 ? atoi(argv[2]) : 4;
        int it = argc > 3 ? atoi(argv[3]) : 400000;
        return run_alloc_bench(th, it);
    }
    if (strcmp(argv[1], "mthp") == 0) {
        const char *mode = argc > 2 ? argv[2] : "default";
        size_t mb = argc > 3 ? (size_t)atol(argv[3]) : 256;
        int hops = argc > 4 ? atoi(argv[4]) : 8000000;
        return run_mthp_bench(mode, mb, hops);
    }
    return 1;
}
