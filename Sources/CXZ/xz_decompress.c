// Thin wrapper around liblzma for XZ decompression.
// macOS ships liblzma.dylib — we link directly via -llzma.
// Since Apple doesn't ship the headers, we declare the minimal API surface here.

#include "xz.h"
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// ---- Minimal liblzma type declarations ----

typedef enum {
    LZMA_OK                 = 0,
    LZMA_STREAM_END         = 1,
    LZMA_NO_CHECK           = 2,
    LZMA_UNSUPPORTED_CHECK  = 3,
    LZMA_GET_CHECK          = 4,
    LZMA_MEM_ERROR          = 5,
    LZMA_MEMLIMIT_ERROR     = 6,
    LZMA_FORMAT_ERROR       = 7,
    LZMA_OPTIONS_ERROR      = 8,
    LZMA_DATA_ERROR         = 9,
    LZMA_BUF_ERROR          = 10,
    LZMA_PROG_ERROR         = 11,
} lzma_ret;

typedef enum {
    LZMA_RESERVED_ENUM      = 0,
    LZMA_RUN                = 0,
    LZMA_SYNC_FLUSH         = 1,
    LZMA_FULL_FLUSH         = 2,
    LZMA_FULL_BARRIER       = 4,
    LZMA_FINISH             = 3
} lzma_action;

typedef struct {
    const uint8_t *next_in;
    size_t avail_in;
    uint64_t total_in;
    uint8_t *next_out;
    size_t avail_out;
    uint64_t total_out;
    void *allocator;
    void *internal;
    void *reserved_ptr1;
    void *reserved_ptr2;
    void *reserved_ptr3;
    void *reserved_ptr4;
    uint64_t reserved_int1;
    uint64_t reserved_int2;
    size_t reserved_int3;
    size_t reserved_int4;
    int reserved_enum1;
    int reserved_enum2;
} lzma_stream;

// ABI-compatible with liblzma 5.4+ lzma_mt (container.h).
typedef struct {
    uint32_t flags;
    uint32_t threads;
    uint64_t block_size;
    uint32_t timeout;
    uint32_t preset;
    const void *filters;
    int check;
    int reserved_enum1;
    int reserved_enum2;
    int reserved_enum3;
    uint32_t reserved_int1;
    uint32_t reserved_int2;
    uint32_t reserved_int3;
    uint32_t reserved_int4;
    uint64_t memlimit_threading;
    uint64_t memlimit_stop;
    uint64_t reserved_int7;
    uint64_t reserved_int8;
    void *reserved_ptr1;
    void *reserved_ptr2;
    void *reserved_ptr3;
    void *reserved_ptr4;
} lzma_mt;

#define LZMA_STREAM_INIT { NULL, 0, 0, NULL, 0, 0, NULL, NULL, NULL, NULL, NULL, NULL, 0, 0, 0, 0, 0, 0 }
#define LZMA_CONCATENATED           0x08U

// Direct calls into liblzma — resolved at link time.
extern lzma_ret lzma_stream_decoder(lzma_stream *strm, uint64_t memlimit, uint32_t flags);
extern lzma_ret lzma_code(lzma_stream *strm, lzma_action action);
extern void     lzma_end(lzma_stream *strm);

typedef lzma_ret (*lzma_stream_decoder_mt_fn)(lzma_stream *strm, const lzma_mt *options);
typedef uint32_t (*lzma_cputhreads_fn)(void);

// ---- Sparse output helpers ----

#define INPUT_BUF_SIZE      (1024 * 1024)
#define OUTPUT_BUF_SIZE     (1024 * 1024)
#define SPARSE_CHUNK_SIZE   4096
#define DECODER_MEMLIMIT    (128ULL * 1024 * 1024)
#define MT_MEMLIMIT_THREADS (1024ULL * 1024 * 1024)
#define MT_MEMLIMIT_STOP    (2048ULL * 1024 * 1024)

static int is_all_zero(const uint8_t *buf, size_t len) {
    size_t i = 0;
    while (i + sizeof(uint64_t) <= len) {
        uint64_t word;
        memcpy(&word, buf + i, sizeof(word));
        if (word != 0) {
            return 0;
        }
        i += sizeof(uint64_t);
    }
    while (i < len) {
        if (buf[i] != 0) {
            return 0;
        }
        i++;
    }
    return 1;
}

static int write_all(int fd, const uint8_t *buf, size_t len) {
    size_t written = 0;
    while (written < len) {
        ssize_t n = write(fd, buf + written, len - written);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        written += (size_t)n;
    }
    return 0;
}

// Write decompressed bytes sparsely: all-zero 4 KiB blocks advance the file
// offset instead of allocating blocks on APFS. A 32 GiB full HA OS image is
// mostly zeros (~28 GiB), so skipping zero blocks cuts both disk allocation
// and write I/O by an order of magnitude.
static int write_sparse_buffer(
    int fd,
    const uint8_t *buf,
    size_t len,
    off_t *pending_zeros,
    off_t *total_out
) {
    size_t pos = 0;
    while (pos < len) {
        size_t chunk = (len - pos >= SPARSE_CHUNK_SIZE) ? SPARSE_CHUNK_SIZE : (len - pos);
        if (is_all_zero(buf + pos, chunk)) {
            *pending_zeros += (off_t)chunk;
            *total_out += (off_t)chunk;
            pos += chunk;
            continue;
        }

        size_t run_start = pos;
        pos += chunk;
        while (pos < len) {
            size_t next = (len - pos >= SPARSE_CHUNK_SIZE) ? SPARSE_CHUNK_SIZE : (len - pos);
            if (is_all_zero(buf + pos, next)) {
                break;
            }
            pos += next;
        }
        size_t run_len = pos - run_start;

        if (*pending_zeros > 0) {
            if (lseek(fd, *pending_zeros, SEEK_CUR) == (off_t)-1) {
                return -1;
            }
            *pending_zeros = 0;
        }
        if (write_all(fd, buf + run_start, run_len) != 0) {
            return -1;
        }
        *total_out += (off_t)run_len;
    }
    return 0;
}

static lzma_ret init_decoder(lzma_stream *strm) {
    // Prefer liblzma 5.4+'s multi-threaded decoder when present: multi-block
    // .xz images (such as HA OS full images, with ~2,700 independent blocks)
    // decode in parallel across all cores instead of saturating one.
    lzma_stream_decoder_mt_fn decoder_mt =
        (lzma_stream_decoder_mt_fn)dlsym(RTLD_DEFAULT, "lzma_stream_decoder_mt");
    if (decoder_mt) {
        lzma_cputhreads_fn cputhreads =
            (lzma_cputhreads_fn)dlsym(RTLD_DEFAULT, "lzma_cputhreads");
        uint32_t threads = cputhreads ? cputhreads() : 1;
        if (threads == 0) {
            threads = 1;
        }
        lzma_mt mt;
        memset(&mt, 0, sizeof(mt));
        mt.flags = LZMA_CONCATENATED;
        mt.threads = threads;
        mt.timeout = 0;
        mt.memlimit_threading = MT_MEMLIMIT_THREADS;
        mt.memlimit_stop = MT_MEMLIMIT_STOP;
        return decoder_mt(strm, &mt);
    }
    return lzma_stream_decoder(strm, DECODER_MEMLIMIT, LZMA_CONCATENATED);
}

// ---- Implementation ----

int xz_decompress_file(const char *input_path, const char *output_path) {
    // Open input file — disable stdio buffering since we manage our own
    // 1 MiB buffers; this avoids double-buffering overhead.
    FILE *in = fopen(input_path, "rb");
    if (!in) {
        perror("fopen input");
        return 1;
    }
    setvbuf(in, NULL, _IONBF, 0);

    // Open output file with POSIX fd so we can leave sparse holes via lseek/ftruncate.
    int out_fd = open(output_path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (out_fd < 0) {
        perror("open output");
        fclose(in);
        return 1;
    }

    // Allocate buffers
    uint8_t *in_buf = malloc(INPUT_BUF_SIZE);
    uint8_t *out_buf = malloc(OUTPUT_BUF_SIZE);
    if (!in_buf || !out_buf) {
        fprintf(stderr, "malloc failed\n");
        free(in_buf);
        free(out_buf);
        close(out_fd);
        remove(output_path);
        fclose(in);
        return 1;
    }

    // Initialize decoder (LZMA_CONCATENATED handles multi-stream .xz archives)
    lzma_stream strm = LZMA_STREAM_INIT;
    lzma_ret ret = init_decoder(&strm);
    if (ret != LZMA_OK) {
        fprintf(stderr, "lzma decoder init failed: %d\n", ret);
        goto cleanup;
    }

    // Decompress loop
    strm.next_in = NULL;
    strm.avail_in = 0;
    strm.next_out = out_buf;
    strm.avail_out = OUTPUT_BUF_SIZE;

    lzma_action action = LZMA_RUN;
    off_t pending_zeros = 0;
    off_t total_out = 0;
    int done = 0;

    while (!done) {
        // Refill input buffer
        if (strm.avail_in == 0 && !feof(in)) {
            strm.next_in = in_buf;
            strm.avail_in = fread(in_buf, 1, INPUT_BUF_SIZE, in);
            if (ferror(in)) {
                perror("fread");
                ret = LZMA_PROG_ERROR;
                goto cleanup;
            }
            if (feof(in)) {
                action = LZMA_FINISH;
            }
        }

        ret = lzma_code(&strm, action);

        // Flush output when buffer is full or we're finishing
        if (strm.avail_out == 0 || ret == LZMA_STREAM_END) {
            size_t write_size = OUTPUT_BUF_SIZE - strm.avail_out;
            if (write_size > 0 &&
                write_sparse_buffer(out_fd, out_buf, write_size, &pending_zeros, &total_out) != 0) {
                perror("write");
                ret = LZMA_PROG_ERROR;
                goto cleanup;
            }
            strm.next_out = out_buf;
            strm.avail_out = OUTPUT_BUF_SIZE;
        }

        if (ret == LZMA_STREAM_END) {
            done = 1;
        } else if (ret != LZMA_OK) {
            fprintf(stderr, "lzma_code error: %d\n", ret);
            goto cleanup;
        }
    }

    // Materialize any trailing zero run as a sparse hole via ftruncate.
    if (pending_zeros > 0 && ftruncate(out_fd, total_out) != 0) {
        perror("ftruncate");
        ret = LZMA_PROG_ERROR;
    }

cleanup:
    lzma_end(&strm);
    free(in_buf);
    free(out_buf);
    int close_err = close(out_fd);
    fclose(in);

    if (ret != LZMA_STREAM_END || close_err != 0) {
        if (close_err != 0) {
            perror("close output");
        }
        // Remove partial output on error
        remove(output_path);
        return 1;
    }

    return 0;
}
