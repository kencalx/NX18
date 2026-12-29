"""backports.zstd shim re-exporting compression.zstd."""
from compression.zstd import ZstdDecompressor, ZstdDict, ZstdError, decompress, open  # noqa: F401
