CC ?= clang-21
CFLAGS ?= -O2 -march=tigerlake -Wall -Wextra

all: bench-mfixup ../benchmarks/bench-filemap-rcu

bench-mfixup: bench-mfixup.c
	$(CC) $(CFLAGS) $< -o $@

../benchmarks/bench-filemap-rcu: ../benchmarks/bench-filemap-rcu.c
	$(CC) $(CFLAGS) -pthread $< -o $@

clean:
	rm -f bench-mfixup ../benchmarks/bench-filemap-rcu

.PHONY: all clean
