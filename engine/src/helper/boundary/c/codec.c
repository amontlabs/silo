// One push interface over the three decoders a reply's or a request's content coding needs:
// zlib (gzip, deflate and the raw deflate of WebSocket messages), zstd and brotli.
//
// Each step takes some input and fills some output, and says how much of each it used. Nothing
// is read from anywhere else, so the caller decides when bytes arrive and how much is decoded.
// The memory a hostile stream can make a decoder take is bounded here: zstd's window is held to
// 8 MiB, the limit browsers apply to this coding; brotli's largest window is 16 MiB; zlib's is
// 32 KiB.

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>
#include <zstd.h>
#include <brotli/decode.h>

enum { SILO_GZIP = 1, SILO_ZLIB = 2, SILO_RAW_DEFLATE = 3, SILO_ZSTD = 4, SILO_BROTLI = 5 };
enum { SILO_MORE = 0, SILO_END = 1, SILO_BAD = -1, SILO_NO_MEMORY = -2 };

typedef struct silo_dec {
    int kind;
    z_stream z;
    int z_open;
    // A gzip or zlib stream ended: the next input byte starts another member, or is refused.
    int z_ended;
    ZSTD_DStream *zstd;
    // Whether a zstd frame is under way: the end of input inside one is a cut stream.
    int zstd_mid_frame;
    BrotliDecoderState *br;
} silo_dec;

static int z_window(int kind) {
    switch (kind) {
    case SILO_GZIP: return 15 + 16;
    case SILO_ZLIB: return 15;
    default: return -15;
    }
}

silo_dec *silo_dec_new(int kind) {
    silo_dec *d = calloc(1, sizeof *d);
    if (!d) return NULL;
    d->kind = kind;
    switch (kind) {
    case SILO_GZIP:
    case SILO_ZLIB:
    case SILO_RAW_DEFLATE:
        if (inflateInit2(&d->z, z_window(kind)) != Z_OK) { free(d); return NULL; }
        d->z_open = 1;
        break;
    case SILO_ZSTD:
        d->zstd = ZSTD_createDStream();
        if (!d->zstd) { free(d); return NULL; }
        ZSTD_DCtx_setParameter(d->zstd, ZSTD_d_windowLogMax, 23);
        break;
    case SILO_BROTLI:
        d->br = BrotliDecoderCreateInstance(NULL, NULL, NULL);
        if (!d->br) { free(d); return NULL; }
        break;
    default:
        free(d);
        return NULL;
    }
    return d;
}

void silo_dec_free(silo_dec *d) {
    if (!d) return;
    if (d->z_open) inflateEnd(&d->z);
    if (d->zstd) ZSTD_freeDStream(d->zstd);
    if (d->br) BrotliDecoderDestroyInstance(d->br);
    free(d);
}

// Decodes from `in` into `out`. Returns SILO_MORE when it can go on with more input or more room
// for output, SILO_END when the stream ended and nothing is left of it, or an error.
int silo_dec_step(silo_dec *d, const uint8_t *in, size_t in_len, size_t *in_used,
                  uint8_t *out, size_t out_cap, size_t *out_made) {
    *in_used = 0;
    *out_made = 0;
    switch (d->kind) {
    case SILO_GZIP:
    case SILO_ZLIB:
    case SILO_RAW_DEFLATE: {
        if (d->z_ended) {
            if (in_len == 0) return SILO_END;
            // Bytes after the end of a gzip member are another member. After a zlib or a raw
            // stream they are not part of it.
            if (d->kind != SILO_GZIP) return SILO_BAD;
            if (inflateReset(&d->z) != Z_OK) return SILO_BAD;
            d->z_ended = 0;
        }
        d->z.next_in = (Bytef *)in;
        d->z.avail_in = (uInt)(in_len > 0x40000000 ? 0x40000000 : in_len);
        d->z.next_out = out;
        d->z.avail_out = (uInt)(out_cap > 0x40000000 ? 0x40000000 : out_cap);
        uInt in_before = d->z.avail_in, out_before = d->z.avail_out;
        int rc = inflate(&d->z, Z_NO_FLUSH);
        *in_used = in_before - d->z.avail_in;
        *out_made = out_before - d->z.avail_out;
        if (rc == Z_STREAM_END) {
            d->z_ended = 1;
            return *in_used < in_len ? SILO_MORE : SILO_END;
        }
        if (rc == Z_OK || rc == Z_BUF_ERROR) return SILO_MORE;
        if (rc == Z_MEM_ERROR) return SILO_NO_MEMORY;
        return SILO_BAD;
    }
    case SILO_ZSTD: {
        ZSTD_inBuffer zin = { in, in_len, 0 };
        ZSTD_outBuffer zout = { out, out_cap, 0 };
        size_t rc = ZSTD_decompressStream(d->zstd, &zout, &zin);
        *in_used = zin.pos;
        *out_made = zout.pos;
        if (ZSTD_isError(rc)) return ZSTD_getErrorCode(rc) == ZSTD_error_memory_allocation ? SILO_NO_MEMORY : SILO_BAD;
        d->zstd_mid_frame = rc != 0;
        // 0 says a frame ended and all of it was written. Another frame may follow.
        return (rc == 0 && zin.pos == in_len) ? SILO_END : SILO_MORE;
    }
    case SILO_BROTLI: {
        size_t avail_in = in_len, avail_out = out_cap;
        const uint8_t *next_in = in;
        uint8_t *next_out = out;
        if (BrotliDecoderIsFinished(d->br)) return in_len == 0 ? SILO_END : SILO_BAD;
        BrotliDecoderResult rc = BrotliDecoderDecompressStream(d->br, &avail_in, &next_in, &avail_out, &next_out, NULL);
        *in_used = in_len - avail_in;
        *out_made = out_cap - avail_out;
        if (rc == BROTLI_DECODER_RESULT_ERROR) return SILO_BAD;
        if (rc == BROTLI_DECODER_RESULT_SUCCESS) return avail_in == 0 ? SILO_END : SILO_BAD;
        return SILO_MORE;
    }
    }
    return SILO_BAD;
}

// Whether the input so far ends where a stream ends: not inside a member or a frame.
int silo_dec_at_end(silo_dec *d) {
    switch (d->kind) {
    case SILO_GZIP:
    case SILO_ZLIB:
    case SILO_RAW_DEFLATE:
        return d->z_ended;
    case SILO_ZSTD:
        return !d->zstd_mid_frame;
    case SILO_BROTLI:
        return BrotliDecoderIsFinished(d->br);
    }
    return 0;
}

// For the messages of a WebSocket with `permessage-deflate`: each message is a piece of one raw
// deflate stream that goes on from message to message. Nothing to do between two messages but
// feed the four bytes the sender left out, which the caller does.
const char *silo_codec_versions(void) {
    static char text[96];
    uint32_t br = BrotliDecoderVersion();
    snprintf(text, sizeof text, "zlib %s, zstd %s, brotli %u.%u.%u", zlibVersion(), ZSTD_versionString(),
             br >> 24, (br >> 12) & 0xfff, br & 0xfff);
    return text;
}
