// Compressors, for the benchmark and the tests only: the boundary itself never compresses.
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <zlib.h>
#include <zstd.h>
#include <brotli/encode.h>

// Compresses `in` into `out` in one of the codings a reply can be in. `flush_every` cuts the
// stream into pieces that each decode on their own, as a host does for a stream of events; 0
// compresses it in one piece. Returns the size, or 0 when `out` is too small.
size_t silo_bench_compress(int kind, const uint8_t *in, size_t in_len, uint8_t *out, size_t out_cap, size_t flush_every) {
    if (kind == 1 || kind == 2) {
        z_stream z;
        memset(&z, 0, sizeof z);
        if (deflateInit2(&z, 6, Z_DEFLATED, kind == 1 ? 15 + 16 : 15, 8, Z_DEFAULT_STRATEGY) != Z_OK) return 0;
        z.next_out = out;
        z.avail_out = (uInt)out_cap;
        size_t at = 0;
        while (at < in_len) {
            size_t n = flush_every && in_len - at > flush_every ? flush_every : in_len - at;
            z.next_in = (Bytef *)in + at;
            z.avail_in = (uInt)n;
            at += n;
            if (deflate(&z, at == in_len ? Z_FINISH : Z_SYNC_FLUSH) == Z_STREAM_ERROR || z.avail_in != 0) {
                deflateEnd(&z);
                return 0;
            }
        }
        if (in_len == 0) deflate(&z, Z_FINISH);
        size_t made = out_cap - z.avail_out;
        deflateEnd(&z);
        return made;
    }
    if (kind == 4) {
        ZSTD_CCtx *c = ZSTD_createCCtx();
        ZSTD_CCtx_setParameter(c, ZSTD_c_compressionLevel, 3);
        ZSTD_outBuffer zout = { out, out_cap, 0 };
        size_t at = 0;
        do {
            size_t n = flush_every && in_len - at > flush_every ? flush_every : in_len - at;
            ZSTD_inBuffer zin = { in + at, n, 0 };
            at += n;
            size_t left;
            do {
                left = ZSTD_compressStream2(c, &zout, &zin, at == in_len ? ZSTD_e_end : ZSTD_e_flush);
                if (ZSTD_isError(left) || (left != 0 && zout.pos == zout.size)) {
                    ZSTD_freeCCtx(c);
                    return 0;
                }
            } while (left != 0);
        } while (at < in_len);
        ZSTD_freeCCtx(c);
        return zout.pos;
    }
    if (kind == 5) {
        BrotliEncoderState *s = BrotliEncoderCreateInstance(NULL, NULL, NULL);
        BrotliEncoderSetParameter(s, BROTLI_PARAM_QUALITY, 5);
        size_t avail_out = out_cap;
        uint8_t *next_out = out;
        size_t at = 0;
        do {
            size_t n = flush_every && in_len - at > flush_every ? flush_every : in_len - at;
            size_t avail_in = n;
            const uint8_t *next_in = in + at;
            at += n;
            BrotliEncoderOperation op = at == in_len ? BROTLI_OPERATION_FINISH : BROTLI_OPERATION_FLUSH;
            do {
                if (!BrotliEncoderCompressStream(s, op, &avail_in, &next_in, &avail_out, &next_out, NULL) || avail_out == 0) {
                    BrotliEncoderDestroyInstance(s);
                    return 0;
                }
            } while (avail_in != 0 || BrotliEncoderHasMoreOutput(s));
        } while (at < in_len);
        BrotliEncoderDestroyInstance(s);
        return out_cap - avail_out;
    }
    return 0;
}
