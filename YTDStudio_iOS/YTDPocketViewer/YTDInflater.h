#include <stddef.h>
#include <stdint.h>
uint8_t *ytd_inflate_raw(const uint8_t *input, size_t input_len, size_t *output_len);
void ytd_free(uint8_t *pointer);
uint8_t *ytd_deflate_raw(const uint8_t *input, size_t input_len, size_t *output_len);
uint8_t *ytd_inflate_raw_ex(const uint8_t *input, size_t input_len, size_t *output_len, size_t *consumed);
uint8_t *ytd_deflate_raw_best(const uint8_t *input, size_t input_len, size_t *output_len);
void *ytd_stream_new(int deflating, int level);
int ytd_stream_step(void *handle, const uint8_t *in, size_t in_len, uint8_t *out, size_t out_cap,
                    int finish, size_t *consumed, size_t *produced);
void ytd_stream_free(void *handle);
uint32_t ytd_crc32(uint32_t crc, const uint8_t *data, size_t len);
