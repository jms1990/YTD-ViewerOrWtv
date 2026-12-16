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
