// A minimal standalone driver for libFuzzer-style targets.
//
// libFuzzer's own runtime (libclang_rt.fuzzer_osx.a) is absent from some Xcode
// toolchains, so coverage-guided fuzzing cannot link with those.
// This driver runs the exact same LLVMFuzzerTestOneInput entry points without
// coverage feedback: it replays every seed, then applies bounded random byte
// mutations for a wall-clock budget. Compiled with -fsanitize=address, a
// memory-safety bug in the parser still aborts and is caught. When a toolchain
// that ships the fuzzer runtime is available, the same harness files link with
// -fsanitize=fuzzer for real coverage-guided fuzzing (see Scripts/fuzz.sh).
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <dirent.h>

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size);

// When FUZZ_REPRO names a path, the current input is written there right before
// each call. After an ASan abort the file holds the reproducer. I/O per exec is
// slow, so this is only for short repro runs, not the timed smoke pass.
static const char *repro_path = NULL;
static void dump_repro(const uint8_t *data, size_t size) {
    if (!repro_path) return;
    FILE *f = fopen(repro_path, "wb");
    if (!f) return;
    if (size) fwrite(data, 1, size, f);
    fclose(f);
}
// Weak default: a harness that needs setup provides a strong definition that
// overrides this one; harnesses that don't get this no-op. Only the standalone
// build links this file, so it never collides with the real libFuzzer runtime.
__attribute__((weak)) int LLVMFuzzerInitialize(int *argc, char ***argv) {
    (void)argc; (void)argv; return 0;
}

static uint64_t rng_state = 0x2545F4914F6CDD1DULL;
static uint64_t xorshift64(void) {
    uint64_t x = rng_state;
    x ^= x << 13; x ^= x >> 7; x ^= x << 17;
    return rng_state = x;
}

static long now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}

// Load a file into a freshly malloc'd buffer. Returns length, -1 on error.
static long load_file(const char *path, uint8_t **out) {
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (n < 0) { fclose(f); return -1; }
    uint8_t *buf = (uint8_t *)malloc(n ? n : 1);
    if (!buf) { fclose(f); return -1; }
    if (n > 0 && fread(buf, 1, n, f) != (size_t)n) { free(buf); fclose(f); return -1; }
    fclose(f);
    *out = buf;
    return n;
}

// Corpus held in memory as (buf,len) pairs.
#define MAX_CORPUS 4096
static uint8_t *corpus[MAX_CORPUS];
static size_t corpus_len[MAX_CORPUS];
static int corpus_count = 0;

static void add_corpus(const uint8_t *data, size_t len) {
    if (corpus_count >= MAX_CORPUS) return;
    uint8_t *copy = (uint8_t *)malloc(len ? len : 1);
    if (!copy) return;
    if (len) memcpy(copy, data, len);
    corpus[corpus_count] = copy;
    corpus_len[corpus_count] = len;
    corpus_count++;
}

int main(int argc, char **argv) {
    LLVMFuzzerInitialize(&argc, &argv);

    long budget_ms = 60000;
    const char *env_secs = getenv("FUZZ_SECONDS");
    if (env_secs) budget_ms = atol(env_secs) * 1000L;
    // Deterministic by default so a crash reproduces on a rerun with the same
    // seeds. Set FUZZ_RANDOMIZE=1 to draw a fresh sequence from the clock.
    if (getenv("FUZZ_RANDOMIZE"))
        rng_state ^= (uint64_t)now_ms() * 0x9E3779B97F4A7C15ULL + 1;
    repro_path = getenv("FUZZ_REPRO");

    // Every command-line argument is a seed directory or file.
    for (int i = 1; i < argc; i++) {
        DIR *d = opendir(argv[i]);
        if (d) {
            struct dirent *e;
            while ((e = readdir(d)) != NULL) {
                if (e->d_name[0] == '.') continue;
                char path[4096];
                snprintf(path, sizeof(path), "%s/%s", argv[i], e->d_name);
                uint8_t *buf; long n = load_file(path, &buf);
                if (n >= 0) { add_corpus(buf, n); free(buf); }
            }
            closedir(d);
        } else {
            uint8_t *buf; long n = load_file(argv[i], &buf);
            if (n >= 0) { add_corpus(buf, n); free(buf); }
        }
    }

    // Always replay the seeds first (deterministic, exercises valid paths).
    long execs = 0;
    for (int i = 0; i < corpus_count; i++) {
        dump_repro(corpus[i], corpus_len[i]);
        LLVMFuzzerTestOneInput(corpus[i], corpus_len[i]);
        execs++;
    }
    if (corpus_count == 0) {
        // No seeds: start from a single empty input so mutation has something.
        add_corpus((const uint8_t *)"", 0);
    }

    // Mutation loop until the time budget runs out.
    uint8_t *scratch = (uint8_t *)malloc(65536);
    long start = now_ms();
    while (now_ms() - start < budget_ms) {
        for (int rep = 0; rep < 2000; rep++) {
            int base = (int)(xorshift64() % corpus_count);
            size_t len = corpus_len[base];
            if (len > 65536) len = 65536;
            memcpy(scratch, corpus[base], len);
            // Apply 1..8 random mutations.
            int muts = 1 + (int)(xorshift64() % 8);
            for (int m = 0; m < muts; m++) {
                int op = (int)(xorshift64() % 3);
                if (op == 0 && len > 0) {            // flip a byte
                    scratch[xorshift64() % len] ^= (uint8_t)(1 << (xorshift64() % 8));
                } else if (op == 1 && len > 0) {     // set a random byte
                    scratch[xorshift64() % len] = (uint8_t)(xorshift64() & 0xFF);
                } else if (op == 2 && len < 65536) { // append a byte
                    scratch[len++] = (uint8_t)(xorshift64() & 0xFF);
                }
            }
            dump_repro(scratch, len);
            LLVMFuzzerTestOneInput(scratch, len);
            execs++;
        }
    }
    free(scratch);
    printf("done: %ld executions over %ld ms, %d seeds\n", execs, now_ms() - start, corpus_count);
    return 0;
}
