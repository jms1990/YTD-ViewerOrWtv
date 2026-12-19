#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <zlib.h>

uint8_t *ytd_inflate_raw(const uint8_t *input, size_t input_len, size_t *output_len) {
    if (!input || !output_len || input_len == 0) return NULL;
    *output_len = 0;
    z_stream stream = {0};
    if (inflateInit2(&stream, -MAX_WBITS) != Z_OK) return NULL;

    size_t capacity = 65536;
    uint8_t *output = (uint8_t *)malloc(capacity);
    if (!output) { inflateEnd(&stream); return NULL; }
    stream.next_in = (Bytef *)input;
    stream.avail_in = (uInt)input_len;
    int status = Z_OK;

    while (status == Z_OK) {
        if (stream.total_out == capacity) {
            if (capacity >= 256u * 1024u * 1024u) { status = Z_MEM_ERROR; break; }
            size_t next = capacity * 2;
            uint8_t *grown = (uint8_t *)realloc(output, next);
            if (!grown) { status = Z_MEM_ERROR; break; }
            output = grown;
            capacity = next;
        }
        stream.next_out = output + stream.total_out;
        stream.avail_out = (uInt)(capacity - stream.total_out);
        status = inflate(&stream, Z_NO_FLUSH);
    }
    if (status == Z_STREAM_END) {
        *output_len = (size_t)stream.total_out;
        inflateEnd(&stream);
        return output;
    }
    inflateEnd(&stream);
    free(output);
    return NULL;
}
void ytd_free(uint8_t *pointer) { free(pointer); }


uint8_t *ytd_deflate_raw(const uint8_t *input, size_t input_len, size_t *output_len) {
    if (!input || !output_len || input_len == 0 || input_len > 0xFFFFFFFFu) return NULL;
    *output_len = 0;
    z_stream stream = {0};
    if (deflateInit2(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED,
                     -MAX_WBITS, 8, Z_DEFAULT_STRATEGY) != Z_OK) return NULL;
    uLong bound = deflateBound(&stream, (uLong)input_len);
    uint8_t *output = (uint8_t *)malloc((size_t)bound);
    if (!output) { deflateEnd(&stream); return NULL; }
    stream.next_in = (Bytef *)input;
    stream.avail_in = (uInt)input_len;
    stream.next_out = output;
    stream.avail_out = (uInt)bound;
    int status = deflate(&stream, Z_FINISH);
    if (status != Z_STREAM_END) {
        deflateEnd(&stream); free(output); return NULL;
    }
    *output_len = (size_t)stream.total_out;
    deflateEnd(&stream);
    return output;
}


/* Same as ytd_inflate_raw but also reports how many input bytes the DEFLATE stream consumed,
   so callers can refuse files with trailing bytes after the stream. */
uint8_t *ytd_inflate_raw_ex(const uint8_t *input, size_t input_len, size_t *output_len, size_t *consumed) {
    if (!input || !output_len || !consumed || input_len == 0) return NULL;
    *output_len = 0; *consumed = 0;
    z_stream stream = {0};
    if (inflateInit2(&stream, -MAX_WBITS) != Z_OK) return NULL;
    size_t capacity = 65536;
    uint8_t *output = (uint8_t *)malloc(capacity);
    if (!output) { inflateEnd(&stream); return NULL; }
    stream.next_in = (Bytef *)input;
    stream.avail_in = (uInt)input_len;
    int status = Z_OK;
    while (status == Z_OK) {
        if (stream.total_out == capacity) {
            if (capacity >= 256u * 1024u * 1024u) { status = Z_MEM_ERROR; break; }
            size_t next = capacity * 2;
            uint8_t *grown = (uint8_t *)realloc(output, next);
            if (!grown) { status = Z_MEM_ERROR; break; }
            output = grown; capacity = next;
        }
        stream.next_out = output + stream.total_out;
        stream.avail_out = (uInt)(capacity - stream.total_out);
        status = inflate(&stream, Z_NO_FLUSH);
    }
    if (status == Z_STREAM_END) {
        *output_len = (size_t)stream.total_out;
        *consumed = (size_t)stream.total_in;
        inflateEnd(&stream);
        return output;
    }
    inflateEnd(&stream); free(output);
    return NULL;
}

/* Raw DEFLATE at maximum compression (level 9, memLevel 9). */
uint8_t *ytd_deflate_raw_best(const uint8_t *input, size_t input_len, size_t *output_len) {
    if (!input || !output_len || input_len == 0 || input_len > 0xFFFFFFFFu) return NULL;
    *output_len = 0;
    z_stream stream = {0};
    if (deflateInit2(&stream, Z_BEST_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 9, Z_DEFAULT_STRATEGY) != Z_OK) return NULL;
    uLong bound = deflateBound(&stream, (uLong)input_len);
    uint8_t *output = (uint8_t *)malloc((size_t)bound);
    if (!output) { deflateEnd(&stream); return NULL; }
    stream.next_in = (Bytef *)input; stream.avail_in = (uInt)input_len;
    stream.next_out = output; stream.avail_out = (uInt)bound;
    int status = deflate(&stream, Z_FINISH);
    if (status != Z_STREAM_END) { deflateEnd(&stream); free(output); return NULL; }
    *output_len = (size_t)stream.total_out;
    deflateEnd(&stream);
    return output;
}

/* ---- Streaming helpers (bounded memory) used by ZipArchive.swift ---- */
struct ytd_zstream { z_stream z; int deflating; };

void *ytd_stream_new(int deflating, int level) {
    struct ytd_zstream *s = (struct ytd_zstream *)calloc(1, sizeof(struct ytd_zstream));
    if (!s) return NULL;
    s->deflating = deflating;
    int rc = deflating ? deflateInit2(&s->z, level, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY)
                       : inflateInit2(&s->z, -15);
    if (rc != Z_OK) { free(s); return NULL; }
    return s;
}

/* Returns 0 = more, 1 = stream end, negative = zlib error. finish only matters when deflating. */
int ytd_stream_step(void *handle, const uint8_t *in, size_t in_len, uint8_t *out, size_t out_cap,
                    int finish, size_t *consumed, size_t *produced) {
    struct ytd_zstream *s = (struct ytd_zstream *)handle;
    if (!s || in_len > 0x7FFFFFFF || out_cap > 0x7FFFFFFF) return -100;
    s->z.next_in = (Bytef *)in; s->z.avail_in = (uInt)in_len;
    s->z.next_out = out; s->z.avail_out = (uInt)out_cap;
    int rc = s->deflating ? deflate(&s->z, finish ? Z_FINISH : Z_NO_FLUSH) : inflate(&s->z, Z_NO_FLUSH);
    *consumed = in_len - s->z.avail_in;
    *produced = out_cap - s->z.avail_out;
    if (rc == Z_STREAM_END) return 1;
    if (rc == Z_OK) return 0;
    if (rc == Z_BUF_ERROR && (*consumed > 0 || *produced > 0)) return 0;
    if (rc == Z_BUF_ERROR && in_len == 0 && !finish) return 0;
    return rc < 0 ? rc : -101;
}

void ytd_stream_free(void *handle) {
    struct ytd_zstream *s = (struct ytd_zstream *)handle;
    if (!s) return;
    if (s->deflating) deflateEnd(&s->z); else inflateEnd(&s->z);
    free(s);
}

uint32_t ytd_crc32(uint32_t crc, const uint8_t *data, size_t len) {
    while (len > 0) {
        uInt chunk = len > 0x40000000 ? 0x40000000 : (uInt)len;
        crc = (uint32_t)crc32(crc, data, chunk);
        data += chunk; len -= chunk;
    }
    return crc;
}
