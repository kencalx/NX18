# zstd (Zstandard single-file decoder)

Meta's Zstandard (`https://github.com/meta/zstd`, BSD-3-Clause), release **v1.6.0**, generated with `build/single_file_libs/create_single_file_decoder.sh` (`zstddeclib.c`) plus `lib/zstd.h`, `lib/zstd_errors.h` and `LICENSE`, unmodified.

Used by the host on macOS and iOS (`dm/host/dm_zstd.h`, `dm/host/romfs_image.h`, `dm/gfx/nvn/msl_image.h`) to decompress `DMROMFS2` Zstandard shader libraries (including trained `.zdict` dictionaries) and seekable block-Zstandard RomFS entries. Built into `gen/zstd/libzstd.a` by `dm/host/Makefile` and automatically included in iOS builds via `dm/ios/tools/gen_build.py`.
