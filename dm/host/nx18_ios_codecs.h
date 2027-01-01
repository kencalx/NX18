// Native C codecs exposed to embedded iOS CPython (_nx18_native).
// Reuses already-linked ZSTD_* symbols from libnx18_ios_host.a (never double-link zstddeclib.c)
// and Apple CommonCrypto for AES ECB/CBC.
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Decompress one raw LZ4 block (with optional dictionary bytes prepended in virtual history).
// Returns 0 on success with *out_len written, non-zero on failure.
int nx18_lz4_block_decompress(const uint8_t *src, size_t src_len,
                              uint8_t *dst, size_t dst_cap,
                              const uint8_t *dict, size_t dict_len,
                              size_t *out_len,
                              char *err_buf, size_t err_cap);

// Decompress one LZ4 frame (magic 0x184D2204, linked/independent blocks, optional checksums).
// Caller frees *out_buf with free(). Returns 0 on success, non-zero on failure.
int nx18_lz4_frame_decompress(const uint8_t *src, size_t src_len,
                              uint8_t **out_buf, size_t *out_len,
                              char *err_buf, size_t err_cap);

// Decompress one raw LZMA1 stream (matching Python lzma.FORMAT_RAW + FILTER_LZMA1).
// Stops cleanly on either max_output bytes (when max_output > 0) or the LZMA1 EOS marker.
// Caller frees *out_buf with free(). Returns 0 on success, non-zero on failure.
int nx18_lzma_raw_decompress_alloc(const uint8_t *src, size_t src_len,
                                   size_t max_output,
                                   uint32_t lc, uint32_t lp, uint32_t pb,
                                   uint32_t dict_size,
                                   uint8_t **out_buf, size_t *out_len,
                                   char *err_buf, size_t err_cap);

// Bounds-checked LZO1X-1 decompressor. Returns 0 on success with *out_len written, non-zero on failure.
int nx18_lzo1x_decompress_safe(const uint8_t *src, size_t src_len,
                               uint8_t *dst, size_t dst_cap,
                               size_t *out_len);

// AES-128/192/256 ECB (has_iv == 0) or CBC (has_iv != 0) decryption via Apple CommonCrypto.
// No padding removal. dst must hold at least data_len bytes.
int nx18_aes_decrypt(const uint8_t *key, size_t key_len,
                     const uint8_t *data, size_t data_len,
                     const uint8_t *iv, int has_iv,
                     uint8_t *dst,
                     char *err_buf, size_t err_cap);

// AES-128-CTR (big-endian 128-bit counter: [iv_prefix(8), (byte_offset >> 4) BE(8)])
// at an arbitrary byte_offset via Apple CommonCrypto. Supports in-place or out-of-place dst.
int nx18_aes128_ctr_crypt_offset(const uint8_t *key,
                                 const uint8_t *iv_prefix,
                                 uint64_t byte_offset,
                                 const uint8_t *data,
                                 size_t data_len,
                                 uint8_t *dst,
                                 char *err_buf,
                                 size_t err_cap);

// Zstd single-shot or streaming decompression using libnx18_ios_host.a's linked ZSTD_* symbols.
// Caller frees *out_buf with free().
int nx18_zstd_decompress_alloc(const uint8_t *src, size_t src_len,
                               const uint8_t *dict, size_t dict_len,
                               size_t max_output,
                               uint8_t **out_buf, size_t *out_len,
                               char *err_buf, size_t err_cap);

// Stateful single-frame streaming Zstd decompressor (matches Python compression.zstd.ZstdDecompressor).
typedef struct nx18_zstd_stream nx18_zstd_stream_t;

nx18_zstd_stream_t *nx18_zstd_stream_new(const uint8_t *dict, size_t dict_len,
                                         char *err_buf, size_t err_cap);

// Feeds `data[0..data_len]` (or drains buffered input when data_len == 0) into `st`.
// When max_length >= 0, emits at most max_length bytes and retains unconsumed input for subsequent calls.
// Sets *out_eof = 1 as soon as the current Zstd frame finishes (ignoring trailing bytes).
// Caller frees *out_buf with free(). Returns 0 on success, non-zero on failure.
int nx18_zstd_stream_decompress(nx18_zstd_stream_t *st,
                                const uint8_t *data, size_t data_len,
                                int64_t max_length,
                                uint8_t **out_buf, size_t *out_len,
                                int *out_eof, int *out_needs_input,
                                char *err_buf, size_t err_cap);

void nx18_zstd_stream_free(nx18_zstd_stream_t *st);

#ifdef __cplusplus
}
#endif
