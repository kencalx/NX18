"""lz4.block shim backed by `_nx18_native` on iOS."""
import _nx18_native  # pyright: ignore[reportMissingImports]


class LZ4BlockError(Exception):
    pass


def decompress(source, uncompressed_size=-1, dict=b'', return_bytearray=False):
    if uncompressed_size is None or uncompressed_size < 0:
        raise LZ4BlockError('uncompressed_size is required for lz4.block.decompress on iOS')
    try:
        out = _nx18_native.lz4_block_decompress(
            bytes(source),
            int(uncompressed_size),
            bytes(dict) if dict else b'',
        )
    except Exception as exc:
        raise LZ4BlockError(str(exc)) from exc
    return bytearray(out) if return_bytearray else out
