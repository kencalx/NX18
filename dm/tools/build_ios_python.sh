#!/usr/bin/env bash
set -euo pipefail

# Cross-compile CPython 3.13 (PEP 730) as a self-contained static library
# for arm64-apple-ios27.2 (no OpenSSL/libffi/SQLite/third-party deps).
#
# Outputs under ${PYTHON_IOS_DIR:-/Volumes/LaCie/tools/python-ios}:
#   iphoneos/libpython3.13.a   - merged static libpython + HACL* SHA2 + static stdlib modules
#   iphoneos/ldflags.txt       - exact linker flags for embedding on iOS
#   include/python3.13/        - CPython C API headers + generated pyconfig.h
#   python313.zip              - trimmed stdlib zip + _sysconfigdata

PYTHON_VERSION="${PYTHON_VERSION:-3.13.18}"
PYTHON_SHORT="${PYTHON_VERSION%.*}"
PYTHON_ZIP_NAME="python${PYTHON_SHORT//./}.zip"
PYTHON_IOS_DIR="${PYTHON_IOS_DIR:-/Volumes/LaCie/tools/python-ios}"
BUILD_PYTHON="${BUILD_PYTHON:-/opt/homebrew/opt/python@3.13/bin/python3.13}"
IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-27.2}"

if [[ ! -x "$BUILD_PYTHON" ]]; then
  echo "ERROR: build python not found at $BUILD_PYTHON" >&2
  exit 1
fi

HOST_PY_VER="$("$BUILD_PYTHON" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro}")')"
if [[ "$HOST_PY_VER" != "$PYTHON_VERSION" ]]; then
  echo "WARNING: BUILD_PYTHON ($HOST_PY_VER) != PYTHON_VERSION ($PYTHON_VERSION)" >&2
fi

SRC_ROOT="$PYTHON_IOS_DIR/src"
TARBALL="$SRC_ROOT/Python-${PYTHON_VERSION}.tar.xz"
SRC_DIR="$SRC_ROOT/Python-${PYTHON_VERSION}"
BUILD_DIR="$PYTHON_IOS_DIR/build/iphoneos-arm64"
FRAMEWORK_STAGE="$PYTHON_IOS_DIR/build/framework"
OUT_LIB_DIR="$PYTHON_IOS_DIR/iphoneos"
OUT_INC_DIR="$PYTHON_IOS_DIR/include/python${PYTHON_SHORT}"
OUT_ZIP="$PYTHON_IOS_DIR/$PYTHON_ZIP_NAME"
OUT_LDFLAGS="$OUT_LIB_DIR/ldflags.txt"
VERIFY_DIR="$PYTHON_IOS_DIR/build/link-test"

NCPU="$(sysctl -n hw.ncpu 2>/dev/null || echo 8)"

mkdir -p "$SRC_ROOT" "$OUT_LIB_DIR" "$PYTHON_IOS_DIR/build"

# 1. Download and extract official CPython source tarball
if [[ ! -f "$TARBALL" ]]; then
  echo "==> Downloading Python-${PYTHON_VERSION}.tar.xz"
  curl -fSL -o "${TARBALL}.tmp" "https://www.python.org/ftp/python/${PYTHON_VERSION}/Python-${PYTHON_VERSION}.tar.xz"
  mv -f "${TARBALL}.tmp" "$TARBALL"
fi

if [[ ! -d "$SRC_DIR" ]]; then
  echo "==> Extracting Python-${PYTHON_VERSION}.tar.xz"
  tar -xf "$TARBALL" -C "$SRC_ROOT"
fi

# 2. Prepare clean out-of-tree build directory with static Modules/Setup.local
echo "==> Configuring CPython ${PYTHON_VERSION} for aarch64-apple-ios${IPHONEOS_DEPLOYMENT_TARGET}"
rm -rf "$BUILD_DIR" "$FRAMEWORK_STAGE"
mkdir -p "$BUILD_DIR/Modules"

# Note: Modules/Setup.bootstrap.in already compiles core builtins statically
# (atexit, faulthandler, posix, _signal, _tracemalloc, _suggestions, _codecs,
# _collections, errno, _io, itertools, _sre, _sysconfig, _thread, time,
# _typing, _weakref, _abc, _functools, _locale, _operator, _stat, _symtable, pwd).
# Enable every additional zero-third-party-dep C extension statically here, and
# explicitly disable modules requiring external libraries or unsupported iOS APIs.
cat > "$BUILD_DIR/Modules/Setup.local" <<'EOF'
*static*
array arraymodule.c
_bisect _bisectmodule.c
_contextvars _contextvarsmodule.c
_csv _csv.c
_heapq _heapqmodule.c
_json _json.c
_opcode _opcode.c
_pickle _pickle.c
_queue _queuemodule.c
_random _randommodule.c
_struct _struct.c
math mathmodule.c
cmath cmathmodule.c
_statistics _statisticsmodule.c
_datetime _datetimemodule.c
binascii binascii.c
zlib zlibmodule.c
_md5 md5module.c -I$(srcdir)/Modules/_hacl/include _hacl/Hacl_Hash_MD5.c -D_BSD_SOURCE -D_DEFAULT_SOURCE
_sha1 sha1module.c -I$(srcdir)/Modules/_hacl/include _hacl/Hacl_Hash_SHA1.c -D_BSD_SOURCE -D_DEFAULT_SOURCE
_sha2 sha2module.c -I$(srcdir)/Modules/_hacl/include Modules/_hacl/libHacl_Hash_SHA2.a
_sha3 sha3module.c -I$(srcdir)/Modules/_hacl/include _hacl/Hacl_Hash_SHA3.c -D_BSD_SOURCE -D_DEFAULT_SOURCE
_blake2 _blake2/blake2module.c _blake2/blake2b_impl.c _blake2/blake2s_impl.c
unicodedata unicodedata.c
fcntl fcntlmodule.c
grp grpmodule.c
mmap mmapmodule.c
resource resource.c
select selectmodule.c
_socket socketmodule.c

*disabled*
_asyncio
_bz2
_codecs_cn
_codecs_hk
_codecs_iso2022
_codecs_jp
_codecs_kr
_codecs_tw
_ctypes
_ctypes_test
_curses
_curses_panel
_dbm
_decimal
_elementtree
_gdbm
_hashlib
_interpchannels
_interpreters
_interpqueues
_lsprof
_lzma
_multibytecodec
_multiprocessing
_posixshmem
_posixsubprocess
_scproxy
_sqlite3
_ssl
_testbuffer
_testcapi
_testclinic
_testclinic_limited
_testexternalinspection
_testimportmultiple
_testinternalcapi
_testlimitedcapi
_testmultiphase
_testsinglephase
_tkinter
_uuid
_xxtestfuzz
_zoneinfo
pyexpat
readline
syslog
termios
xxlimited
xxlimited_35
xxsubtype
EOF

(
  cd "$BUILD_DIR"
  export PATH="$SRC_DIR/iOS/Resources/bin:$PATH"
  export IPHONEOS_DEPLOYMENT_TARGET="$IPHONEOS_DEPLOYMENT_TARGET"
  export PKG_CONFIG=false
  export PKG_CONFIG_LIBDIR=""

  "$SRC_DIR/configure" \
    --host="aarch64-apple-ios${IPHONEOS_DEPLOYMENT_TARGET}" \
    --build="aarch64-apple-darwin" \
    --enable-framework="$FRAMEWORK_STAGE" \
    --with-build-python="$BUILD_PYTHON" \
    --without-ensurepip \
    --disable-test-modules \
    --without-readline \
    --without-dtrace \
    --disable-ipv6
)

# 3. Build static libpython, HACL* SHA2 archive, and sysconfigdata
echo "==> Building libpython${PYTHON_SHORT}.a (jobs=${NCPU})"
(
  cd "$BUILD_DIR"
  export PATH="$SRC_DIR/iOS/Resources/bin:$PATH"
  export IPHONEOS_DEPLOYMENT_TARGET="$IPHONEOS_DEPLOYMENT_TARGET"

  make -j"$NCPU" "Modules/_hacl/libHacl_Hash_SHA2.a" "libpython${PYTHON_SHORT}.a" pybuilddir.txt
)

# 4. Merge libpython3.13.a + internal static helper archives into a single static archive
echo "==> Merging static archives into $OUT_LIB_DIR/libpython${PYTHON_SHORT}.a"
LIBTOOL="$(xcrun --sdk iphoneos -f libtool)"
MERGE_LIBS=("$BUILD_DIR/libpython${PYTHON_SHORT}.a")
if [[ -f "$BUILD_DIR/Modules/_hacl/libHacl_Hash_SHA2.a" ]]; then
  MERGE_LIBS+=("$BUILD_DIR/Modules/_hacl/libHacl_Hash_SHA2.a")
fi
"$LIBTOOL" -static -o "$OUT_LIB_DIR/libpython${PYTHON_SHORT}.a.tmp" "${MERGE_LIBS[@]}"
mv -f "$OUT_LIB_DIR/libpython${PYTHON_SHORT}.a.tmp" "$OUT_LIB_DIR/libpython${PYTHON_SHORT}.a"

# 5. Copy public & internal headers + generated pyconfig.h
echo "==> Installing headers into $OUT_INC_DIR"
rm -rf "$OUT_INC_DIR"
mkdir -p "$OUT_INC_DIR"
cp -R "$SRC_DIR/Include/." "$OUT_INC_DIR/"
cp -f "$BUILD_DIR/pyconfig.h" "$OUT_INC_DIR/pyconfig.h"

# 6. Package trimmed stdlib zip
echo "==> Packaging trimmed stdlib into $OUT_ZIP"
STDLIB_STAGE="$PYTHON_IOS_DIR/build/stdlib-stage"
rm -rf "$STDLIB_STAGE"
mkdir -p "$STDLIB_STAGE"
cp -R "$SRC_DIR/Lib/." "$STDLIB_STAGE/"

PYBUILDDIR="$(cat "$BUILD_DIR/pybuilddir.txt")"
for f in "$BUILD_DIR/$PYBUILDDIR"/_sysconfigdata_*.py; do
  if [[ -f "$f" ]]; then
    cp -f "$f" "$STDLIB_STAGE/"
  fi
done

rm -rf \
  "$STDLIB_STAGE/test" \
  "$STDLIB_STAGE/unittest/test" \
  "$STDLIB_STAGE/idlelib" \
  "$STDLIB_STAGE/tkinter" \
  "$STDLIB_STAGE/turtledemo" \
  "$STDLIB_STAGE/pydoc_data" \
  "$STDLIB_STAGE/ensurepip" \
  "$STDLIB_STAGE/venv" \
  "$STDLIB_STAGE/lib2to3"

find "$STDLIB_STAGE" \( -name '__pycache__' -type d -o -name '*.pyc' -o -name '*.pyo' -o -name '.DS_Store' \) -exec rm -rf {} +

rm -f "${OUT_ZIP}.tmp" "$OUT_ZIP"
(
  cd "$STDLIB_STAGE"
  zip -qr -9 "${OUT_ZIP}.tmp" .
)
mv -f "${OUT_ZIP}.tmp" "$OUT_ZIP"

# 7. Write linker flags
printf '%s\n' "-force_load $OUT_LIB_DIR/libpython${PYTHON_SHORT}.a -lz -lm" > "$OUT_LDFLAGS"

# 8. Verify symbols and arm64-apple-ios link test
echo "==> Auditing exported PyInit_* symbols in $OUT_LIB_DIR/libpython${PYTHON_SHORT}.a"
NM_OUT="$VERIFY_DIR/symbols.txt"
rm -rf "$VERIFY_DIR"
mkdir -p "$VERIFY_DIR"
nm -gU "$OUT_LIB_DIR/libpython${PYTHON_SHORT}.a" > "$NM_OUT"

REQUIRED_SYMS=(
  _PyInit__json
  _PyInit__struct
  _PyInit__sha2
  _PyInit__md5
  _PyInit__sha1
  _PyInit__blake2
  _PyInit_zlib
  _PyInit_math
  _PyInit_mmap
  _PyInit_binascii
  _PyInit__bisect
  _PyInit__heapq
  _PyInit__random
  _PyInit_array
  _PyInit_select
  _PyInit_fcntl
  _PyInit_itertools
  _PyInit_time
  _PyInit__collections
)

MISSING=0
for sym in "${REQUIRED_SYMS[@]}"; do
  if grep -qE " T ${sym}$" "$NM_OUT"; then
    echo "  OK: $sym"
  else
    echo "  MISSING: $sym" >&2
    MISSING=1
  fi
done
if [[ "$MISSING" -ne 0 ]]; then
  echo "ERROR: one or more required PyInit symbols are missing" >&2
  exit 1
fi

echo "==> Running arm64-apple-ios${IPHONEOS_DEPLOYMENT_TARGET} link test"
cat > "$VERIFY_DIR/test_embed.c" <<'EOF'
#include <Python.h>
#include <stdio.h>

static PyObject *dummy_init(void) { return NULL; }

int main(int argc, char **argv) {
    (void)argc;
    (void)argv;
    PyImport_AppendInittab("_nx18_probe", dummy_init);
    PyConfig cfg;
    PyConfig_InitIsolatedConfig(&cfg);
    PyStatus st = Py_InitializeFromConfig(&cfg);
    PyConfig_Clear(&cfg);
    if (PyStatus_Exception(st)) {
        return 1;
    }
    int rc = PyRun_SimpleString("import json, struct, hashlib, zlib, math, mmap, binascii, bisect, heapq, random, array, select, fcntl\n");
    if (Py_FinalizeEx() < 0) {
        return 2;
    }
    return rc;
}
EOF

# shellcheck disable=SC2046
xcrun --sdk iphoneos clang \
  -target "arm64-apple-ios${IPHONEOS_DEPLOYMENT_TARGET}" \
  -I"$OUT_INC_DIR" \
  "$VERIFY_DIR/test_embed.c" \
  $(cat "$OUT_LDFLAGS") \
  -o "$VERIFY_DIR/test_embed"

file "$VERIFY_DIR/test_embed"
otool -L "$VERIFY_DIR/test_embed"

echo "==> Done:"
ls -lh "$OUT_LIB_DIR/libpython${PYTHON_SHORT}.a" "$OUT_ZIP" "$OUT_LDFLAGS"
echo "  headers: $OUT_INC_DIR"
echo "  ldflags: $(cat "$OUT_LDFLAGS")"
