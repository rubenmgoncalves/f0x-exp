#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

static inline uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

/*
 * Benchmarks slow GUP (pin_user_pages_remote -> __get_user_pages -> follow_page_pte)
 * via process_vm_readv() on both 4 KiB base pages (MADV_NOHUGEPAGE) and
 * 64 KiB mTHP / default pages, plus mlock/munlock (populate_vma_page_range -> __get_user_pages).
 */
static void run_case(const char *label, int nohuge, size_t mb, int iters) {
    size_t sz = mb * 1024ULL * 1024ULL;
    size_t map_sz = sz + (2ULL << 20);

    uint8_t *raw_src = mmap(NULL, map_sz, PROT_READ | PROT_WRITE,
                            MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    uint8_t *raw_dst = mmap(NULL, map_sz, PROT_READ | PROT_WRITE,
                            MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (raw_src == MAP_FAILED || raw_dst == MAP_FAILED) {
        perror("mmap");
        exit(1);
    }

    uintptr_t mask = (2ULL << 20) - 1;
    uint8_t *src = (uint8_t *)(((uintptr_t)raw_src + mask) & ~mask);
    uint8_t *dst = (uint8_t *)(((uintptr_t)raw_dst + mask) & ~mask);

    if (nohuge) {
        madvise(src, sz, MADV_NOHUGEPAGE);
        madvise(dst, sz, MADV_NOHUGEPAGE);
    }

    /* Fault all pages so GUP hits resident PTEs / 64kB mTHP folios */
    for (size_t off = 0; off < sz; off += 4096) {
        src[off] = (uint8_t)(off >> 12);
        dst[off] = 0;
    }

    /* Measure process_vm_readv (uses pin_user_pages_remote -> slow __get_user_pages) */
    struct iovec local  = { .iov_base = dst, .iov_len = sz };
    struct iovec remote = { .iov_base = src, .iov_len = sz };
    pid_t me = getpid();

    /* Warmup */
    if (process_vm_readv(me, &local, 1, &remote, 1, 0) != (ssize_t)sz) {
        perror("process_vm_readv");
        exit(1);
    }

    uint64_t t0 = now_ns();
    for (int i = 0; i < iters; i++) {
        ssize_t n = process_vm_readv(me, &local, 1, &remote, 1, 0);
        if (n != (ssize_t)sz) {
            perror("process_vm_readv");
            exit(1);
        }
    }
    uint64_t t1 = now_ns();

    /* Also measure pipe vmsplice() + splice() (fast GUP pin_user_pages_fast) */
    int pfd[2];
    if (pipe(pfd) != 0) { perror("pipe"); exit(1); }
    fcntl(pfd[0], F_SETPIPE_SZ, 1048576);
    int null_fd = open("/dev/null", O_WRONLY);

    uint64_t t2 = now_ns();
    size_t chunk = 512 * 1024; /* 512 KiB per vmsplice */
    int vmsplice_iters = 64;
    for (int i = 0; i < vmsplice_iters; i++) {
        struct iovec iv = { .iov_base = src + ((size_t)i * chunk) % sz, .iov_len = chunk };
        ssize_t n = vmsplice(pfd[1], &iv, 1, 0);
        if (n <= 0) { perror("vmsplice"); exit(1); }
        ssize_t s = splice(pfd[0], NULL, null_fd, NULL, (size_t)n, 0);
        if (s != n) { perror("splice"); exit(1); }
    }
    uint64_t t3 = now_ns();

    close(null_fd);
    close(pfd[0]);
    close(pfd[1]);

    double readv_ms = (double)(t1 - t0) / 1e6 / iters;
    double readv_gbs = ((double)sz * iters / ((double)(t1 - t0) / 1e9)) / (1024.0 * 1024.0 * 1024.0);
    double vmsplice_us = (double)(t3 - t2) / 1e3 / vmsplice_iters;
    double vmsplice_gbs = ((double)chunk * vmsplice_iters / ((double)(t3 - t2) / 1e9)) / (1024.0 * 1024.0 * 1024.0);

    printf("  %-18s | slow-GUP process_vm_readv(%zuMiB): %6.2f ms (%5.2f GB/s) | fast-GUP vmsplice(512K): %6.1f us (%5.2f GB/s)\n",
           label, mb, readv_ms, readv_gbs, vmsplice_us, vmsplice_gbs);

    munmap(raw_src, map_sz);
    munmap(raw_dst, map_sz);
}

int main(void) {
    printf("=== GUP Slow (process_vm_readv) + Fast (vmsplice) Benchmark ===\n");
    run_case("4KiB (nohuge)", 1, 32, 20);
    run_case("64KiB mTHP (def)", 0, 32, 20);
    return 0;
}
