/*
 * fogzchunk - write stdin to stdout as one zstd frame per content-defined chunk.
 *
 *   fogzchunk [-T <threads>] [--ultra] -<level>
 *
 * What: the input (a partclone stream) is cut into chunks with a gear rolling
 * hash over the decoded bytes. Each chunk becomes one independent zstd frame
 * (checksum and content size set). The frames follow each other with nothing
 * between them, so `zstd -dc` and `zstdmt -dc` read the file as one stream.
 *
 * Why: a change in the partition then changes only the frames that hold it.
 * The other frames stay byte-identical between two captures of the same
 * partition, so chunk replication and the archive tier can reuse them
 * (fogproject#2331 phase B). `zstdmt --rsyncable` only helps for the part of
 * the stream a block boundary happens to leave alone; this makes the cut
 * points depend on the content.
 *
 * Chunking: minimum 32 KiB; after that, cut when the low 17 bits of the hash
 * are zero; maximum 512 KiB. The mean chunk is about 160 KiB. The gear table
 * is generated from a fixed seed (see gear_init). Changing the seed, the
 * masks or the limits moves every cut point, so old and new images stop
 * sharing frames. Do not change them.
 *
 * Threads: the main thread reads and cuts chunks, N worker threads compress
 * them, one writer thread emits the frames in input order. Each chunk goes to
 * a slot of a ring of 2 x N slots, so memory stays bounded: each slot holds the
 * 512 KiB input and a ZSTD_compressBound(512 KiB) output buffer, so about
 * N x 2 x 1 MiB, plus the 256 KiB read buffer and the zstd contexts. The frame bytes do
 * not depend on the thread that made them, so the output is identical for
 * every -T value.
 *
 * Errors: a read, write or compress error prints one line on stderr and the
 * exit status is 1. SIGPIPE is ignored so a closed stdout shows up as a failed
 * write() (EPIPE) instead of killing the process silently.
 *
 * C99, libzstd and pthreads only.
 */
#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <zstd.h>

#define CHUNK_MIN  ((size_t)32 * 1024)
#define CHUNK_MAX  ((size_t)512 * 1024)
#define CUT_MASK   ((((uint64_t)1) << 17) - 1)
#define DEFAULT_LEVEL 3 /* zstd's own default, used when no -<level> is given */
#define READ_BUF   ((size_t)256 * 1024)

enum { SLOT_EMPTY = 0, SLOT_FILLED, SLOT_DONE };

typedef struct {
    int state;            /* SLOT_*, guarded by mu */
    size_t inlen;         /* chunk length */
    size_t outlen;        /* frame length */
    unsigned char *in;    /* CHUNK_MAX bytes */
    unsigned char *out;   /* ZSTD_compressBound(CHUNK_MAX) bytes */
} slot_t;

static uint64_t gear[256];

static slot_t *slots;
static size_t nslots;
static size_t out_cap;
static int level = DEFAULT_LEVEL;

/* All of the following are guarded by mu. */
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t work_cv = PTHREAD_COND_INITIALIZER;   /* a chunk is ready to compress */
static pthread_cond_t change_cv = PTHREAD_COND_INITIALIZER; /* a slot changed state */
static uint64_t produced; /* chunks published by the reader */
static uint64_t claimed;  /* chunks taken by workers */
static uint64_t written;  /* frames written by the writer */
static int eof;           /* the reader has published its last chunk */
static int failed;        /* some thread hit an error; everyone stops */

/* Print one error line (the first one only) and tell every thread to stop. */
static void fail(const char *fmt, ...)
{
    va_list ap;

    pthread_mutex_lock(&mu);
    if (!failed) {
        failed = 1;
        fputs("fogzchunk: ", stderr);
        va_start(ap, fmt);
        vfprintf(stderr, fmt, ap);
        va_end(ap);
        fputc('\n', stderr);
    }
    pthread_cond_broadcast(&work_cv);
    pthread_cond_broadcast(&change_cv);
    pthread_mutex_unlock(&mu);
}

/*
 * Fill the gear table: 256 random 64-bit values from splitmix64, started from a
 * fixed seed. The values only need to be well mixed and the same on every
 * build, so a small public-domain PRNG is enough and no table is pasted in.
 */
static void gear_init(void)
{
    uint64_t state = UINT64_C(0x466F675A4368756E); /* "FogZChun" */
    int i;

    for (i = 0; i < 256; i++) {
        uint64_t z;

        state += UINT64_C(0x9E3779B97F4A7C15);
        z = state;
        z = (z ^ (z >> 30)) * UINT64_C(0xBF58476D1CE4E5B9);
        z = (z ^ (z >> 27)) * UINT64_C(0x94D049BB133111EB);
        gear[i] = z ^ (z >> 31);
    }
}

/* Compress the slot's chunk into one frame. Runs until the reader is done. */
static void *worker(void *arg)
{
    ZSTD_CCtx *cctx = ZSTD_createCCtx();

    (void)arg;
    if (cctx == NULL ||
        ZSTD_isError(ZSTD_CCtx_setParameter(cctx, ZSTD_c_compressionLevel, level)) ||
        ZSTD_isError(ZSTD_CCtx_setParameter(cctx, ZSTD_c_checksumFlag, 1)) ||
        ZSTD_isError(ZSTD_CCtx_setParameter(cctx, ZSTD_c_contentSizeFlag, 1))) {
        fail("cannot set up the compressor");
        ZSTD_freeCCtx(cctx);
        return NULL;
    }
    for (;;) {
        uint64_t seq;
        slot_t *s;
        size_t r;

        pthread_mutex_lock(&mu);
        while (!failed && claimed == produced && !eof)
            pthread_cond_wait(&work_cv, &mu);
        if (failed || claimed == produced) { /* equal here means eof */
            pthread_mutex_unlock(&mu);
            break;
        }
        seq = claimed++;
        pthread_mutex_unlock(&mu);

        s = &slots[seq % nslots];
        /* compress2 pledges the chunk length itself, which puts the content size in the header. */
        r = ZSTD_compress2(cctx, s->out, out_cap, s->in, s->inlen);
        if (ZSTD_isError(r)) {
            fail("compress error: %s", ZSTD_getErrorName(r));
            break;
        }
        pthread_mutex_lock(&mu);
        s->outlen = r;
        s->state = SLOT_DONE;
        pthread_cond_broadcast(&change_cv);
        pthread_mutex_unlock(&mu);
    }
    ZSTD_freeCCtx(cctx);
    return NULL;
}

/* Write every byte, or report the error. EPIPE arrives here as -1 (SIGPIPE is ignored). */
static int write_all(const unsigned char *p, size_t n)
{
    while (n > 0) {
        ssize_t w = write(STDOUT_FILENO, p, n);

        if (w < 0) {
            if (errno == EINTR)
                continue;
            fail("write error: %s", strerror(errno));
            return -1;
        }
        p += w;
        n -= (size_t)w;
    }
    return 0;
}

/* Emit the frames in input order: wait for slot number `written` to be DONE. */
static void *writer(void *arg)
{
    (void)arg;
    for (;;) {
        slot_t *s;

        pthread_mutex_lock(&mu);
        while (!failed && !(eof && written == produced) &&
               !(written < produced && slots[written % nslots].state == SLOT_DONE))
            pthread_cond_wait(&change_cv, &mu);
        if (failed || written == produced) {
            pthread_mutex_unlock(&mu);
            break;
        }
        s = &slots[written % nslots];
        pthread_mutex_unlock(&mu);

        if (write_all(s->out, s->outlen) != 0)
            break;

        pthread_mutex_lock(&mu);
        s->state = SLOT_EMPTY;
        written++;
        pthread_cond_broadcast(&change_cv);
        pthread_mutex_unlock(&mu);
    }
    return NULL;
}

/* Wait until the next slot in the ring is free. NULL means an error stopped us. */
static slot_t *acquire(void)
{
    slot_t *s;

    pthread_mutex_lock(&mu);
    s = &slots[produced % nslots];
    while (!failed && s->state != SLOT_EMPTY)
        pthread_cond_wait(&change_cv, &mu);
    if (failed)
        s = NULL;
    pthread_mutex_unlock(&mu);
    return s;
}

static void publish(slot_t *s, size_t len)
{
    pthread_mutex_lock(&mu);
    s->inlen = len;
    s->state = SLOT_FILLED;
    produced++;
    pthread_cond_signal(&work_cv);
    pthread_mutex_unlock(&mu);
}

/*
 * Read stdin and cut it into chunks. The hash starts again at each chunk, and
 * only the last 17 bytes reach the 17 low bits, so a cut depends on nearby
 * bytes only; that is what lets an inserted byte move just one or two cuts.
 */
static int reader(void)
{
    static unsigned char rbuf[READ_BUF];
    size_t rpos = 0, rlen = 0, clen = 0;
    uint64_t h = 0;
    slot_t *s = NULL;

    for (;;) {
        size_t i, start;
        int cut = 0;

        if (s == NULL) {
            s = acquire();
            if (s == NULL)
                return -1;
            clen = 0;
            h = 0;
        }
        if (rpos == rlen) {
            ssize_t n = read(STDIN_FILENO, rbuf, sizeof rbuf);

            if (n < 0) {
                if (errno == EINTR)
                    continue;
                fail("read error: %s", strerror(errno));
                return -1;
            }
            if (n == 0) {
                /* The last chunk ends at EOF. Empty input still gets one (empty) frame,
                 * because zero frames make `zstd -dc` fail with "unexpected end of file". */
                if (clen > 0 || produced == 0)
                    publish(s, clen);
                return 0;
            }
            rpos = 0;
            rlen = (size_t)n;
        }
        start = rpos;
        for (i = rpos; i < rlen; i++) {
            h = (h << 1) + gear[rbuf[i]];
            clen++;
            if ((clen >= CHUNK_MIN && (h & CUT_MASK) == 0) || clen == CHUNK_MAX) {
                cut = 1;
                i++;
                break;
            }
        }
        memcpy(s->in + (clen - (i - start)), rbuf + start, i - start);
        rpos = i;
        if (cut) {
            publish(s, clen);
            s = NULL;
        }
    }
}

static int parse_int(const char *s, long *out)
{
    char *end;
    long v;

    if (*s == '\0')
        return -1;
    errno = 0;
    v = strtol(s, &end, 10);
    if (errno != 0 || *end != '\0')
        return -1;
    *out = v;
    return 0;
}

int main(int argc, char **argv)
{
    long threads = 0, v;
    int ultra = 0, i;
    pthread_t *tids, wtid;
    size_t started = 0, k;
    int writer_started = 0;

    for (i = 1; i < argc; i++) {
        const char *a = argv[i];

        if (strcmp(a, "--ultra") == 0) {
            ultra = 1;
        } else if (strncmp(a, "-T", 2) == 0) {
            const char *val = a + 2;

            if (*val == '\0') {
                if (++i >= argc) {
                    fprintf(stderr, "fogzchunk: -T needs a number\n");
                    return 1;
                }
                val = argv[i];
            }
            if (parse_int(val, &v) != 0 || v < 0) {
                fprintf(stderr, "fogzchunk: bad thread count: %s\n", val);
                return 1;
            }
            threads = v;
        } else if (a[0] == '-' && parse_int(a + 1, &v) == 0) {
            level = (int)v;
            /* Level 0 is allowed: FOG sends -0, and zstd maps 0 to its default level. */
            if (v < 0 || v > 22) {
                fprintf(stderr, "fogzchunk: bad level: %s (0 to 19, or 20 to 22 with --ultra)\n", a);
                return 1;
            }
        } else {
            fprintf(stderr, "fogzchunk: unknown argument: %s\n", a);
            return 1;
        }
    }
    /* Same rule as zstd: levels above 19 need --ultra because they use much more memory. */
    if (level > 19 && !ultra) {
        fprintf(stderr, "fogzchunk: level %d needs --ultra\n", level);
        return 1;
    }
    if (threads == 0) {
        long n = sysconf(_SC_NPROCESSORS_ONLN);

        threads = n > 0 ? n : 1;
    }

    gear_init();
    signal(SIGPIPE, SIG_IGN);

    nslots = (size_t)threads * 2;
    out_cap = ZSTD_compressBound(CHUNK_MAX);
    slots = calloc(nslots, sizeof *slots);
    tids = calloc((size_t)threads, sizeof *tids);
    if (slots == NULL || tids == NULL) {
        fprintf(stderr, "fogzchunk: out of memory\n");
        return 1;
    }
    for (k = 0; k < nslots; k++) {
        slots[k].in = malloc(CHUNK_MAX);
        slots[k].out = malloc(out_cap);
        if (slots[k].in == NULL || slots[k].out == NULL) {
            fprintf(stderr, "fogzchunk: out of memory\n");
            return 1;
        }
    }

    if (pthread_create(&wtid, NULL, writer, NULL) != 0)
        fail("cannot start the writer thread");
    else
        writer_started = 1;
    for (k = 0; k < (size_t)threads && !failed; k++) {
        if (pthread_create(&tids[k], NULL, worker, NULL) != 0) {
            fail("cannot start a worker thread");
            break;
        }
        started++;
    }

    if (!failed)
        reader();

    /* Tell the workers and the writer there is nothing more, then wait for them. */
    pthread_mutex_lock(&mu);
    eof = 1;
    pthread_cond_broadcast(&work_cv);
    pthread_cond_broadcast(&change_cv);
    pthread_mutex_unlock(&mu);

    for (k = 0; k < started; k++)
        pthread_join(tids[k], NULL);
    if (writer_started)
        pthread_join(wtid, NULL);

    if (!failed && close(STDOUT_FILENO) != 0)
        fail("write error: %s", strerror(errno));
    return failed ? 1 : 0;
}
