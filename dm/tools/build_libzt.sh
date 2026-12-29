#!/usr/bin/env bash
# Builds ZeroTier libzt 1.8.10 (userspace ZeroTierOne + lwIP TCP/UDP/IP stack, Apache 2.0 post-2026-01-01)
# out-of-tree as static archives for macOS (arm64-apple-macos27.2) and iOS (arm64-apple-ios27.2)
# under ${LIBZT_DIR:-/Volumes/LaCie/tools/libzt}/.
#
# Zero CMake / Xcode bitcode fragility: compiles the exact C/C++ translation units directly with
# xcrun clang/clang++ in parallel and archives with libtool -static, matching build_ios_capstone.sh.
set -euo pipefail

VERSION="1.8.10"
PINNED_COMMIT="a6f6886a8c8c07249f9e5d0cae431848727fe845"
REPO_URL="https://github.com/zerotier/libzt.git"
IOS_MIN="${IPHONEOS_DEPLOYMENT_TARGET:-27.2}"
MAC_MIN="${MACOSX_DEPLOYMENT_TARGET:-27.2}"

WORK="${LIBZT_DIR:-/Volumes/LaCie/tools/libzt}"
SRC_DIR="$WORK/src/libzt-${VERSION}"
INC_OUT_DIR="$WORK/include"
IOS_OUT_DIR="$WORK/iphoneos"
MAC_OUT_DIR="$WORK/macosx"
IOS_LIB="$IOS_OUT_DIR/libzt.a"
MAC_LIB="$MAC_OUT_DIR/libzt.a"
STAMP_FILE="$WORK/.build.stamp"

IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
MAC_SDK="$(xcrun --sdk macosx --show-sdk-path)"
IOS_SDK_VER="$(xcrun --sdk iphoneos --show-sdk-build-version)"
MAC_SDK_VER="$(xcrun --sdk macosx --show-sdk-build-version)"
IOS_CC="$(xcrun --sdk iphoneos -f clang)"
IOS_CXX="$(xcrun --sdk iphoneos -f clang++)"
MAC_CC="$(xcrun --sdk macosx -f clang)"
MAC_CXX="$(xcrun --sdk macosx -f clang++)"
LIBTOOL="$(xcrun --sdk iphoneos -f libtool)"
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 8)"

CURRENT_STAMP="$(
    {
        printf 'version=%s\ncommit=%s\nios_min=%s\nmac_min=%s\nios_sdk=%s\nmac_sdk=%s\n' \
            "$VERSION" "$PINNED_COMMIT" "$IOS_MIN" "$MAC_MIN" "$IOS_SDK_VER" "$MAC_SDK_VER"
        shasum -a 256 "${BASH_SOURCE[0]}"
    } | shasum -a 256 | awk '{print $1}'
)"

if [[ "${FORCE_REBUILD:-0}" != "1" && -f "$STAMP_FILE" && -f "$IOS_LIB" && -f "$MAC_LIB" && -x "$MAC_OUT_DIR/nx18-zt-id" && -f "$INC_OUT_DIR/ZeroTierSockets.h" ]]; then
    if [[ "$(cat "$STAMP_FILE")" == "$CURRENT_STAMP" ]]; then
        echo "==> libzt iOS/macOS libraries are up-to-date ($CURRENT_STAMP)"
        echo "  iphoneos: $IOS_LIB"
        echo "  macosx:   $MAC_LIB"
        echo "  include:  $INC_OUT_DIR"
        exit 0
    fi
fi

mkdir -p "$WORK/src" "$INC_OUT_DIR" "$IOS_OUT_DIR/obj" "$MAC_OUT_DIR/obj"

if [[ ! -d "$SRC_DIR/.git" ]]; then
    rm -rf "$SRC_DIR"
    echo "==> Cloning zerotier/libzt $VERSION ($PINNED_COMMIT)"
    git clone --depth 1 --branch "$VERSION" "$REPO_URL" "$SRC_DIR"
fi

ACTUAL_COMMIT="$(git -C "$SRC_DIR" rev-parse HEAD)"
if [[ "$ACTUAL_COMMIT" != "$PINNED_COMMIT" ]]; then
    echo "[RED] libzt commit mismatch: expected $PINNED_COMMIT, got $ACTUAL_COMMIT" >&2
    exit 1
fi

if [[ ! -f "$SRC_DIR/ext/lwip/src/core/init.c" || ! -f "$SRC_DIR/ext/ZeroTierOne/node/Node.cpp" || ! -f "$SRC_DIR/ext/lwip-contrib/ports/unix/port/sys_arch.c" ]]; then
    echo "==> Initializing libzt submodules (lwip, lwip-contrib, ZeroTierOne, concurrentqueue)"
    git -C "$SRC_DIR" submodule update --init --depth 1
fi

# Stage ZeroTierSockets.h with static linkage on zts_in6addr_any so multiple TUs never collide
python3 - "$SRC_DIR/include/ZeroTierSockets.h" "$INC_OUT_DIR/ZeroTierSockets.h" <<'PY'
import sys
from pathlib import Path
text = Path(sys.argv[1]).read_text(encoding="utf-8")
text = text.replace(
    "\nconst struct zts_in6_addr zts_in6addr_any = ZTS_IN6ADDR_ANY_INIT;",
    "\nstatic const struct zts_in6_addr zts_in6addr_any __attribute__((unused)) = ZTS_IN6ADDR_ANY_INIT;",
)
Path(sys.argv[2]).write_text(text, encoding="utf-8")
PY

ZTO_DIR="$SRC_DIR/ext/ZeroTierOne"
LWIP_DIR="$SRC_DIR/ext/lwip/src"
LWIP_PORT_DIR="$SRC_DIR/ext/lwip-contrib/ports/unix/port"

COMMON_INCS=(
    -I"$ZTO_DIR"
    -I"$ZTO_DIR/include"
    -I"$ZTO_DIR/node"
    -I"$ZTO_DIR/osdep"
    -I"$ZTO_DIR/ext/libnatpmp"
    -I"$ZTO_DIR/ext/prometheus-cpp-lite-1.0/core/include"
    -I"$ZTO_DIR/ext/prometheus-cpp-lite-1.0/simpleapi/include"
    -I"$SRC_DIR/src"
    -I"$INC_OUT_DIR"
    -I"$SRC_DIR/include"
    -I"$SRC_DIR/ext/concurrentqueue"
    -I"$LWIP_DIR/include"
    -I"$LWIP_PORT_DIR/include"
)

ZT_DEFS=(
    -DZT_SDK=1
    -D_USING_LWIP_DEFINITIONS_=0
    -DOMIT_JSON_SUPPORT=1
    -DZTS_DISABLE_CENTRAL_API=1
    -DLWIP_DBG_TYPES_ON=0
    -DNDEBUG
)

build_arch() {
    local label="$1"
    local cc="$2"
    local cxx="$3"
    local sdk="$4"
    local triple="$5"
    local obj_dir="$6"
    local out_a="$7"
    local is_macos="$8"

    echo "==> Compiling libzt $VERSION for $label ($triple)..."
    rm -rf "$obj_dir"
    mkdir -p "$obj_dir"

    python3 - "$SRC_DIR" "$cc" "$cxx" "$sdk" "$triple" "$obj_dir" "$out_a" "$LIBTOOL" "$JOBS" "$is_macos" "$INC_OUT_DIR" <<'PY'
import concurrent.futures
import glob
import os
import subprocess
import sys
from pathlib import Path

src_dir = Path(sys.argv[1])
cc, cxx, sdk, triple = sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
obj_dir, out_a, libtool = Path(sys.argv[6]), Path(sys.argv[7]), sys.argv[8]
jobs = int(sys.argv[9])
is_macos = sys.argv[10] == "1"
inc_out = Path(sys.argv[11])

zto = src_dir / "ext" / "ZeroTierOne"
lwip = src_dir / "ext" / "lwip" / "src"
lwip_port = src_dir / "ext" / "lwip-contrib" / "ports" / "unix" / "port"

incs = [
    f"-I{inc_out}",
    f"-I{zto}",
    f"-I{zto / 'include'}",
    f"-I{zto / 'node'}",
    f"-I{zto / 'osdep'}",
    f"-I{zto / 'ext' / 'libnatpmp'}",
    f"-I{zto / 'ext' / 'prometheus-cpp-lite-1.0' / 'core' / 'include'}",
    f"-I{zto / 'ext' / 'prometheus-cpp-lite-1.0' / 'simpleapi' / 'include'}",
    f"-I{src_dir / 'src'}",
    f"-I{src_dir / 'include'}",
    f"-I{src_dir / 'ext' / 'concurrentqueue'}",
    f"-I{lwip / 'include'}",
    f"-I{lwip_port / 'include'}",
]

base_flags = [
    "-isysroot", sdk,
    "-target", triple,
    "-O3",
    "-fPIC",
    "-fvisibility=hidden",
    "-fstack-protector",
    "-Wno-everything",
    "-DNDEBUG",
    "-DZT_SDK=1",
    "-D_USING_LWIP_DEFINITIONS_=0",
    "-DOMIT_JSON_SUPPORT=1",
    "-DZTS_DISABLE_CENTRAL_API=1",
    "-DLWIP_DBG_TYPES_ON=0",
    *incs,
]

tasks = []

def add(compiler, src: Path, extra=()):
    rel = str(src.relative_to(src_dir)).replace("/", "__")
    obj = obj_dir / f"{rel}.o"
    tasks.append((compiler, src, obj, list(extra)))

# 1. ZeroTierOne core + OSUtils (+ PortMapper/UPnP on macOS; skipped on iOS to avoid router SSDP multicast)
upnp_defs = ["-DZT_USE_MINIUPNPC=1"] if is_macos else []
for p in sorted((zto / "node").glob("*.cpp")):
    add(cxx, p, ["-std=c++14", *upnp_defs])
add(cxx, zto / "osdep" / "OSUtils.cpp", ["-std=c++14", *upnp_defs])
if is_macos:
    add(cxx, zto / "osdep" / "PortMapper.cpp", ["-std=c++14", *upnp_defs])
    for name in ("natpmp.c", "getgateway.c"):
        p = zto / "ext" / "libnatpmp" / name
        if p.is_file():
            add(cc, p, ["-DNATPMP_EXPORTS"])
    mini_defs = [
        "-DZT_USE_MINIUPNPC",
        "-DMINIUPNP_STATICLIB",
        "-D_DARWIN_C_SOURCE",
        "-DMINIUPNPC_SET_SOCKET_TIMEOUT",
        "-DMINIUPNPC_GET_SRC_ADDR",
        "-D_BSD_SOURCE",
        "-D_DEFAULT_SOURCE",
        '-DMINIUPNPC_VERSION_STRING="2.0"',
        '-DUPNP_VERSION_STRING="UPnP/1.1"',
        "-DENABLE_STRNATPMPERR",
        '-DOS_STRING="Darwin/27.0.0"',
        "-DMACOSX",
    ]
    for name in (
        "connecthostport.c", "igd_desc_parse.c", "minisoap.c", "minissdpc.c",
        "miniupnpc.c", "miniwget.c", "minixml.c", "portlistingparse.c",
        "receivedata.c", "upnpcommands.c", "upnpdev.c", "upnperrors.c", "upnpreplyparse.c",
    ):
        p = zto / "ext" / "miniupnpc" / name
        if p.is_file():
            add(cc, p, mini_defs)

# 2. lwIP TCP/UDP/IP stack
lwip_srcs = (
    list((lwip / "netif").glob("*.c"))
    + list((lwip / "api").glob("*.c"))
    + [lwip_port / "sys_arch.c"]
    + list((lwip / "core").glob("*.c"))
    + list((lwip / "core" / "ipv4").glob("*.c"))
    + list((lwip / "core" / "ipv6").glob("*.c"))
)
for p in sorted(lwip_srcs):
    if p.name == "slipif.c":
        continue
    add(cc, p)

# 3. libzt SDK layer (public C API exported with default visibility on ZTS_API)
for p in sorted((src_dir / "src").glob("*.cpp")):
    add(cxx, p, ["-std=c++14", "-fvisibility=default", *upnp_defs])

def run_one(t):
    comp, src, obj, extra = t
    cmd = [comp, *base_flags, *extra, "-c", str(src), "-o", str(obj)]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"Failed compiling {src}:\n{r.stderr}\n{r.stdout}")
    return obj

objs = []
with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
    for obj in pool.map(run_one, tasks):
        objs.append(str(obj))

objs.sort()
out_a.unlink(missing_ok=True)
subprocess.run([libtool, "-static", "-no_warning_for_no_symbols", "-o", str(out_a), *objs], check=True)
print(f"  built {out_a} ({len(objs)} objects, {out_a.stat().st_size / (1024 * 1024):.2f} MB)")
PY
}

build_arch "macOS arm64" "$MAC_CC" "$MAC_CXX" "$MAC_SDK" "arm64-apple-macos${MAC_MIN}" "$MAC_OUT_DIR/obj" "$MAC_LIB" "1"
build_arch "iOS arm64"   "$IOS_CC" "$IOS_CXX" "$IOS_SDK" "arm64-apple-ios${IOS_MIN}"   "$IOS_OUT_DIR/obj" "$IOS_LIB" "0"

# Build lightweight offline Node ID provisioner for Mac Beam UI (zero sockets opened)
ZT_ID_BIN="$MAC_OUT_DIR/nx18-zt-id"
"$MAC_CC" -isysroot "$MAC_SDK" -target "arm64-apple-macos${MAC_MIN}" -O2 -I"$INC_OUT_DIR" -x c - -x none "$MAC_LIB" -lc++ -o "$ZT_ID_BIN" <<'CEOF'
#include <ZeroTierSockets.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

static int mkdir_p(const char *dir) {
    char tmp[PATH_MAX];
    int n = snprintf(tmp, sizeof tmp, "%s", dir);
    if (n <= 0 || (size_t)n >= sizeof tmp) return -1;
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') { *p = '\0'; (void)mkdir(tmp, 0755); *p = '/'; }
    }
    return (mkdir(tmp, 0755) == 0 || errno == EEXIST) ? 0 : -1;
}

static int read_id(const char *dir, char out[16]) {
    char path[PATH_MAX], buf[64] = {0};
    snprintf(path, sizeof path, "%s/identity.public", dir);
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    size_t n = fread(buf, 1, sizeof buf - 1, f);
    fclose(f);
    if (n < 12 || buf[10] != ':') return -1;
    for (int i = 0; i < 10; i++) {
        if (!isxdigit((unsigned char)buf[i])) return -1;
        out[i] = (char)tolower((unsigned char)buf[i]);
    }
    out[10] = '\0';
    return 0;
}

static int write_atomic(const char *dir, const char *name, const char *data, size_t len, mode_t mode) {
    char tmp[PATH_MAX], dst[PATH_MAX];
    snprintf(tmp, sizeof tmp, "%s/.%s.tmp.%d", dir, name, (int)getpid());
    snprintf(dst, sizeof dst, "%s/%s", dir, name);
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, mode);
    if (fd < 0) return -1;
    (void)fchmod(fd, mode);
    if (write(fd, data, len) != (ssize_t)len) { close(fd); unlink(tmp); return -1; }
    close(fd);
    if (rename(tmp, dst) != 0) { unlink(tmp); return -1; }
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2 || !argv[1][0]) return 2;
    const char *dir = argv[1];
    char id[16] = {0};
    if (read_id(dir, id) == 0) { printf("%s\n", id); return 0; }
    if (mkdir_p(dir) != 0) return 1;
    char lpath[PATH_MAX];
    snprintf(lpath, sizeof lpath, "%s/.nx18_zt.lock", dir);
    int lfd = open(lpath, O_CREAT | O_RDWR, 0644);
    if (lfd >= 0) (void)flock(lfd, LOCK_EX);
    if (read_id(dir, id) == 0) {
        if (lfd >= 0) { (void)flock(lfd, LOCK_UN); close(lfd); }
        printf("%s\n", id);
        return 0;
    }
    char kp[ZTS_ID_STR_BUF_LEN + 1] = {0};
    unsigned int klen = ZTS_ID_STR_BUF_LEN;
    if (zts_id_new(kp, &klen) != ZTS_ERR_OK || !zts_id_pair_is_valid(kp, ZTS_ID_STR_BUF_LEN)) {
        if (lfd >= 0) { (void)flock(lfd, LOCK_UN); close(lfd); }
        return 1;
    }
    size_t plen = 0; int colons = 0;
    for (size_t i = 0; i < klen; i++) if (kp[i] == ':' && ++colons == 3) { plen = i; break; }
    int ok = (plen >= 32 &&
              write_atomic(dir, "identity.secret", kp, klen, 0600) == 0 &&
              write_atomic(dir, "identity.public", kp, plen, 0644) == 0 &&
              read_id(dir, id) == 0);
    if (lfd >= 0) { (void)flock(lfd, LOCK_UN); close(lfd); }
    if (!ok) return 1;
    printf("%s\n", id);
    return 0;
}
CEOF

printf '%s\n' "$CURRENT_STAMP" > "$STAMP_FILE"
echo "==> libzt $VERSION ready:"
echo "  macosx:   $MAC_LIB"
echo "  iphoneos: $IOS_LIB"
echo "  include:  $INC_OUT_DIR/ZeroTierSockets.h"
