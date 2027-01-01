"""Capstone 5.0.9 shim backed by native built-in `_nx18_capstone` on iOS."""
from _nx18_capstone import (  # pyright: ignore[reportMissingImports]
    CS_AC_INVALID,
    CS_AC_READ,
    CS_AC_WRITE,
    CS_API_MAJOR,
    CS_API_MINOR,
    CS_ARCH_ALL,
    CS_ARCH_ARM64,
    CS_ERR_ARCH,
    CS_ERR_CSH,
    CS_ERR_DETAIL,
    CS_ERR_DIET,
    CS_ERR_HANDLE,
    CS_ERR_MEM,
    CS_ERR_MEMSETUP,
    CS_ERR_MODE,
    CS_ERR_OK,
    CS_ERR_OPTION,
    CS_ERR_SKIPDATA,
    CS_ERR_VERSION,
    CS_GRP_BRANCH_RELATIVE,
    CS_GRP_CALL,
    CS_GRP_INT,
    CS_GRP_INVALID,
    CS_GRP_IRET,
    CS_GRP_JUMP,
    CS_GRP_PRIVILEGE,
    CS_GRP_RET,
    CS_MODE_ARM,
    CS_MODE_BIG_ENDIAN,
    CS_MODE_LITTLE_ENDIAN,
    CS_OPT_DETAIL,
    CS_OPT_INVALID,
    CS_OPT_MEM,
    CS_OPT_MNEMONIC,
    CS_OPT_MODE,
    CS_OPT_OFF,
    CS_OPT_ON,
    CS_OPT_SKIPDATA,
    CS_OPT_SKIPDATA_SETUP,
    CS_OPT_SYNTAX,
    CS_OPT_UNSIGNED,
    CS_OP_FP,
    CS_OP_IMM,
    CS_OP_INVALID,
    CS_OP_MEM,
    CS_OP_REG,
    Cs,
    CsError,
    CsInsn,
    CsMem,
    CsOp,
    CsShift,
    __version__,
    cs_strerror,
    cs_version,
)
from . import arm64, arm64_const

CS_VERSION_MAJOR = CS_API_MAJOR
CS_VERSION_MINOR = CS_API_MINOR
CS_VERSION_EXTRA = 9


def version_bind():
    return (CS_API_MAJOR, CS_API_MINOR, (CS_API_MAJOR << 8) + CS_API_MINOR)


def cs_support(query):
    return bool(query == CS_ARCH_ARM64 or query == CS_ARCH_ALL)


def cs_disasm_quick(arch, mode, code, offset, count=0):
    yield from Cs(arch, mode).disasm(code, offset, count)


def cs_disasm_lite(arch, mode, code, offset, count=0):
    yield from Cs(arch, mode).disasm_lite(code, offset, count)


def debug():
    major, minor, _ = cs_version()
    return f'python-standard-arm64-c{major}.{minor}-b{CS_API_MAJOR}.{CS_API_MINOR}'


__all__ = [
    'CS_API_MAJOR',
    'CS_API_MINOR',
    'CS_VERSION_MAJOR',
    'CS_VERSION_MINOR',
    'CS_VERSION_EXTRA',
    'CS_ARCH_ARM64',
    'CS_ARCH_ALL',
    'CS_MODE_ARM',
    'CS_MODE_LITTLE_ENDIAN',
    'CS_MODE_BIG_ENDIAN',
    'CS_OPT_INVALID',
    'CS_OPT_SYNTAX',
    'CS_OPT_DETAIL',
    'CS_OPT_MODE',
    'CS_OPT_MEM',
    'CS_OPT_SKIPDATA',
    'CS_OPT_SKIPDATA_SETUP',
    'CS_OPT_MNEMONIC',
    'CS_OPT_UNSIGNED',
    'CS_OPT_ON',
    'CS_OPT_OFF',
    'CS_OP_INVALID',
    'CS_OP_REG',
    'CS_OP_IMM',
    'CS_OP_MEM',
    'CS_OP_FP',
    'CS_GRP_INVALID',
    'CS_GRP_JUMP',
    'CS_GRP_CALL',
    'CS_GRP_RET',
    'CS_GRP_INT',
    'CS_GRP_IRET',
    'CS_GRP_PRIVILEGE',
    'CS_GRP_BRANCH_RELATIVE',
    'CS_AC_INVALID',
    'CS_AC_READ',
    'CS_AC_WRITE',
    'CS_ERR_OK',
    'CS_ERR_MEM',
    'CS_ERR_ARCH',
    'CS_ERR_HANDLE',
    'CS_ERR_CSH',
    'CS_ERR_MODE',
    'CS_ERR_OPTION',
    'CS_ERR_DETAIL',
    'CS_ERR_MEMSETUP',
    'CS_ERR_VERSION',
    'CS_ERR_DIET',
    'CS_ERR_SKIPDATA',
    'Cs',
    'CsInsn',
    'CsOp',
    'CsMem',
    'CsShift',
    'CsError',
    'cs_version',
    'cs_strerror',
    'version_bind',
    'cs_support',
    'cs_disasm_quick',
    'cs_disasm_lite',
    'debug',
    '__version__',
    'arm64',
    'arm64_const',
]
