// SPDX-License-Identifier: MIT
/*
 * bench-filemap-rcu.c — Multi-threaded hot page-cache pread() benchmark
 * Measures Kiryl Shutsemau / Linus Torvalds lockless RCU filemap_read() (0024)
 * with live A/B toggle via /sys/kernel/debug/lockless_page_cache_read.
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static int g_fd;
static volatile int g_stop;

struct worker_arg {
	uint64_t ops;
};

static void *worker(void *arg)
{
	struct worker_arg *wa = arg;
	char buf[256];
	uint64_t ops = 0;
	while (!g_stop) {
		if (pread(g_fd, buf, sizeof(buf), 0) != sizeof(buf))
			break;
		ops++;
	}
	wa->ops = ops;
	return NULL;
}

int main(int argc, char **argv)
{
	int nthreads = argc > 1 ? atoi(argv[1]) : 8;
	int secs = argc > 2 ? atoi(argv[2]) : 2;
	char path[] = "/tmp/f0x-filemap-rcu.XXXXXX";
	g_fd = mkstemp(path);
	if (g_fd < 0) {
		perror("mkstemp");
		return 1;
	}
	unlink(path);

	char page[4096];
	memset(page, 0x5A, sizeof(page));
	if (pwrite(g_fd, page, sizeof(page), 0) != sizeof(page)) {
		perror("pwrite");
		return 1;
	}
	/* Warm folio into hot state so PG_rcu_free activates */
	for (int i = 0; i < 64; i++)
		(void)pread(g_fd, page, 256, 0);

	pthread_t *tids = calloc((size_t)nthreads, sizeof(*tids));
	struct worker_arg *args = calloc((size_t)nthreads, sizeof(*args));
	struct timespec ts0, ts1;
	clock_gettime(CLOCK_MONOTONIC, &ts0);
	for (int i = 0; i < nthreads; i++)
		pthread_create(&tids[i], NULL, worker, &args[i]);
	sleep((unsigned)secs);
	g_stop = 1;
	uint64_t total = 0;
	for (int i = 0; i < nthreads; i++) {
		pthread_join(tids[i], NULL);
		total += args[i].ops;
	}
	clock_gettime(CLOCK_MONOTONIC, &ts1);
	double dt = (ts1.tv_sec - ts0.tv_sec) + (ts1.tv_nsec - ts0.tv_nsec) / 1e9;
	printf("filemap_read_hot (%d threads, 256B pread): %.2f M ops/s (total=%lu in %.2fs)\n",
	       nthreads, (total / dt) / 1e6, (unsigned long)total, dt);
	close(g_fd);
	free(tids);
	free(args);
	return 0;
}
