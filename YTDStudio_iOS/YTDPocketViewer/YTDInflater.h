#include <stddef.h>
#include <stdint.h>
uint8_t *ytd_inflate_raw(const uint8_t *input, size_t input_len, size_t *output_len);
void ytd_free(uint8_t *pointer);
uint8_t *ytd_deflate_raw(const uint8_t *input, size_t input_len, size_t *output_len);
uint8_t *ytd_inflate_raw_ex(const uint8_t *input, size_t input_len, size_t *output_len, size_t *consumed);
uint8_t *ytd_deflate_raw_best(const uint8_t *input, size_t input_len, size_t *output_len);
