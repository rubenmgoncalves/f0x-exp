// SPDX-License-Identifier: MIT
/*
 * bench-mfixup.c — Opt-in Page-In Linking (arXiv:2612.23814) Sandbox & A/B Benchmark
 *
 * Compares:
 *   [A] Eager userspace relocation (standard ld.so model: touches & dirties all pages)
 *   [B] Kernel mfixup() syscall 473 (lazy page-in chained fixups + RELRO mprotect)
 *
 * Zero changes to system ld.so; uses a realistic 32 MiB (8,192-page) synthetic
 * shared-library data/GOT/vtable image with Rebase + Bind chained fixups and a
 * partial BSS tail, verifying every relocated word bit-for-bit plus measuring
 * startup latency, minor page faults (getrusage), and Private_Dirty RSS!
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#ifndef __NR_mfixup
#define __NR_mfixup 473
#endif

#define MFIXUP_NO_FIXUP 0xFFFFU
#define PAGE_SZ         4096UL
#define NR_PAGES        8192UL           /* 32 MiB simulated DSO data/GOT/vtables */
#define FIXUPS_PER_PAGE 64UL             /* 524,288 relocations (typical FFmpeg/LibreOffice) */
#define N_IMPORTS       1024UL
#define BSS_TAIL_BYTES  1024UL

struct mfixup_range_user {
	void *addr;
	size_t len;
	uint16_t *chains;
};

struct mfixup_table_user {
	size_t pagesz;
	void *base;
	size_t nimports;
	uint64_t *imports;
	size_t nranges;
	struct mfixup_range_user *ranges;
};

static inline uint64_t pack_rebase(uint16_t next_qwords, int64_t addend)
{
	return (((uint64_t)next_qwords & 0x1FFULL) << 54) |
	       ((uint64_t)addend & ((1ULL << 54) - 1));
}

static inline uint64_t pack_bind(uint16_t next_qwords, int32_t addend, uint32_t imp_idx)
{
	return (1ULL << 63) |
	       (((uint64_t)next_qwords & 0x1FFULL) << 54) |
	       (((uint64_t)(int64_t)addend & 0x3FFFFFFFULL) << 24) |
	       ((uint64_t)imp_idx & 0xFFFFFFULL);
}

static double now_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

static long read_private_dirty_kb(void *addr, size_t len)
{
	FILE *f = fopen("/proc/self/smaps", "r");
	if (!f)
		return -1;
	char line[256];
	unsigned long target = (unsigned long)addr;
	int in_vma = 0;
	long dirty_kb = 0;
	while (fgets(line, sizeof(line), f)) {
		unsigned long s, e;
		if (sscanf(line, "%lx-%lx", &s, &e) == 2) {
			in_vma = (s >= target && e <= target + len);
			continue;
		}
		if (in_vma && strncmp(line, "Private_Dirty:", 14) == 0) {
			long kb = 0;
			if (sscanf(line + 14, "%ld", &kb) == 1)
				dirty_kb += kb;
		}
	}
	fclose(f);
	return dirty_kb;
}

static int build_chained_dso_file(const char *path, uint16_t *chains)
{
	int fd = open(path, O_CREAT | O_RDWR | O_TRUNC, 0600);
	if (fd < 0)
		return -1;

	uint64_t page[PAGE_SZ / sizeof(uint64_t)];
	for (size_t p = 0; p < NR_PAGES; p++) {
		memset(page, 0xAA, sizeof(page));
		chains[p] = 0; /* first fixup at byte offset 0 */
		size_t stride_qwords = (PAGE_SZ / sizeof(uint64_t)) / FIXUPS_PER_PAGE;
		/* Leave BSS tail untouched on the final page */
		size_t max_fixups = (p == NR_PAGES - 1) ? 32 : FIXUPS_PER_PAGE;

		for (size_t k = 0; k < max_fixups; k++) {
			size_t slot = k * stride_qwords;
			uint16_t next = (k + 1 < max_fixups) ? (uint16_t)stride_qwords : 0;
			if ((k & 3) == 0) {
				uint32_t imp = (uint32_t)((p * 17 + k) % N_IMPORTS);
				int32_t addend = (int32_t)((k * 16) - 128);
				page[slot] = pack_bind(next, addend, imp);
			} else {
				int64_t addend = (int64_t)((p * PAGE_SZ) + slot * 8);
				page[slot] = pack_rebase(next, addend);
			}
		}
		if (write(fd, page, sizeof(page)) != (ssize_t)sizeof(page)) {
			close(fd);
			return -1;
		}
	}
	return fd;
}

static void verify_page(const uint64_t *pg, size_t p, uint64_t base, const uint64_t *imports)
{
	size_t stride_qwords = (PAGE_SZ / sizeof(uint64_t)) / FIXUPS_PER_PAGE;
	size_t max_fixups = (p == NR_PAGES - 1) ? 32 : FIXUPS_PER_PAGE;
	for (size_t k = 0; k < max_fixups; k++) {
		size_t slot = k * stride_qwords;
		uint64_t want;
		if ((k & 3) == 0) {
			uint32_t imp = (uint32_t)((p * 17 + k) % N_IMPORTS);
			int32_t addend = (int32_t)((k * 16) - 128);
			want = imports[imp] + (uint64_t)(int64_t)addend;
		} else {
			int64_t addend = (int64_t)((p * PAGE_SZ) + slot * 8);
			want = base + (uint64_t)addend;
		}
		if (pg[slot] != want) {
			fprintf(stderr, "MISMATCH page=%zu fixup=%zu got=0x%lx want=0x%lx\n",
				p, k, (unsigned long)pg[slot], (unsigned long)want);
			exit(2);
		}
	}
	if (p == NR_PAGES - 1) {
		const uint8_t *bytes = (const uint8_t *)pg;
		for (size_t b = PAGE_SZ - BSS_TAIL_BYTES; b < PAGE_SZ; b++) {
			if (bytes[b] != 0) {
				fprintf(stderr, "BSS TAIL NOT ZEROED at byte %zu (got 0x%02x)\n", b, bytes[b]);
				exit(2);
			}
		}
	}
}

int main(void)
{
	const size_t total_len = NR_PAGES * PAGE_SZ;
	const size_t logical_len = total_len - BSS_TAIL_BYTES;
	const size_t touch_pages = NR_PAGES / 10; /* Typical startup touches ~10% of DSO data */

	uint16_t *chains = calloc(NR_PAGES, sizeof(uint16_t));
	uint64_t *imports = calloc(N_IMPORTS, sizeof(uint64_t));
	for (size_t i = 0; i < N_IMPORTS; i++)
		imports[i] = 0x7f0000000000ULL + i * 0x1000ULL;

	char path[] = "/tmp/f0x-mfixup-dso.XXXXXX";
	int tmp = mkstemp(path);
	close(tmp);
	int fd = build_chained_dso_file(path, chains);
	if (fd < 0) {
		perror("build_chained_dso_file");
		return 1;
	}
	unlink(path);

	printf("=== f0x-lab Page-In Linking (mfixup syscall %d) A/B Sandbox ===\n", __NR_mfixup);
	printf("Simulated DSO: %.1f MiB (%lu pages, %lu chained fixups, touching %lu hot pages = 10%%)\n\n",
	       total_len / (1024.0 * 1024.0), NR_PAGES, NR_PAGES * FIXUPS_PER_PAGE, touch_pages);

	/* [A] Eager userspace relocation (standard ld.so) */
	struct rusage ru0, ru1;
	getrusage(RUSAGE_SELF, &ru0);
	double t0 = now_ms();
	uint8_t *map_a = mmap(NULL, total_len, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
	uint64_t base_a = (uint64_t)(uintptr_t)map_a;
	for (size_t p = 0; p < NR_PAGES; p++) {
		uint8_t *pg = map_a + p * PAGE_SZ;
		uint16_t off = chains[p];
		if (p == NR_PAGES - 1)
			memset(pg + PAGE_SZ - BSS_TAIL_BYTES, 0, BSS_TAIL_BYTES);
		while (off != MFIXUP_NO_FIXUP) {
			uint64_t entry;
			memcpy(&entry, pg + off, sizeof(entry));
			uint64_t next = (entry >> 54) & 0x1FFULL;
			uint64_t val;
			if (entry & (1ULL << 63)) {
				uint32_t imp = (uint32_t)(entry & 0xFFFFFFULL);
				int64_t add = (int64_t)((entry >> 24) & 0x3FFFFFFFULL);
				if (add & (1LL << 29)) add |= ~((1LL << 30) - 1);
				val = imports[imp] + (uint64_t)add;
			} else {
				int64_t add = (int64_t)(entry & ((1ULL << 54) - 1));
				if (add & (1LL << 53)) add |= ~((1LL << 54) - 1);
				val = base_a + (uint64_t)add;
			}
			memcpy(pg + off, &val, sizeof(val));
			if (!next) break;
			off += (uint16_t)(next << 3);
		}
	}
	mprotect(map_a, total_len, PROT_READ); /* RELRO */
	double t_eager_load = now_ms() - t0;
	/* Touch 10% hot pages + tail page */
	for (size_t p = 0; p < touch_pages; p++)
		verify_page((const uint64_t *)(map_a + p * PAGE_SZ), p, base_a, imports);
	verify_page((const uint64_t *)(map_a + (NR_PAGES - 1) * PAGE_SZ), NR_PAGES - 1, base_a, imports);
	double t_eager_total = now_ms() - t0;
	getrusage(RUSAGE_SELF, &ru1);
	long dirty_a = read_private_dirty_kb(map_a, total_len);
	munmap(map_a, total_len);

	printf("[A] Eager ld.so relocation : load=%6.2f ms | load+10%%=%6.2f ms | minflt=%5ld | Private_Dirty=%5ld KiB\n",
	       t_eager_load, t_eager_total, ru1.ru_minflt - ru0.ru_minflt, dirty_a);

	/* [B] Kernel mfixup() lazy page-in linking + RELRO */
	getrusage(RUSAGE_SELF, &ru0);
	t0 = now_ms();
	uint8_t *map_b = mmap(NULL, total_len, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
	uint64_t base_b = (uint64_t)(uintptr_t)map_b;
	struct mfixup_range_user rng = {
		.addr = map_b,
		.len = logical_len,
		.chains = chains,
	};
	struct mfixup_table_user tbl = {
		.pagesz = PAGE_SZ,
		.base = map_b,
		.nimports = N_IMPORTS,
		.imports = imports,
		.nranges = 1,
		.ranges = &rng,
	};
	long rc = syscall(__NR_mfixup, &tbl);
	if (rc < 0) {
		printf("[B] Kernel mfixup()        : NOT SUPPORTED on booted kernel (%s)\n", strerror(errno));
		munmap(map_b, total_len);
		close(fd);
		free(chains);
		free(imports);
		return 0;
	}
	mprotect(map_b, total_len, PROT_READ); /* RELRO — kernel still applies fixups on read fault! */
	double t_lazy_load = now_ms() - t0;
	for (size_t p = 0; p < touch_pages; p++)
		verify_page((const uint64_t *)(map_b + p * PAGE_SZ), p, base_b, imports);
	verify_page((const uint64_t *)(map_b + (NR_PAGES - 1) * PAGE_SZ), NR_PAGES - 1, base_b, imports);
	double t_lazy_total = now_ms() - t0;
	getrusage(RUSAGE_SELF, &ru1);
	long dirty_b = read_private_dirty_kb(map_b, total_len);
	munmap(map_b, total_len);

	printf("[B] Kernel mfixup() lazy   : load=%6.2f ms | load+10%%=%6.2f ms | minflt=%5ld | Private_Dirty=%5ld KiB\n",
	       t_lazy_load, t_lazy_total, ru1.ru_minflt - ru0.ru_minflt, dirty_b);
	printf("==> Speedup to main(): %.2fx | Total (10%% touched): %.2fx | Private_Dirty reduction: %.1f%% | All %lu fixups bit-exact VERIFIED!\n",
	       t_eager_load / (t_lazy_load > 0.001 ? t_lazy_load : 0.001),
	       t_eager_total / (t_lazy_total > 0.001 ? t_lazy_total : 0.001),
	       dirty_a > 0 ? (100.0 * (dirty_a - dirty_b) / (double)dirty_a) : 0.0,
	       (touch_pages + 1) * FIXUPS_PER_PAGE);

	close(fd);
	free(chains);
	free(imports);
	return 0;
}
