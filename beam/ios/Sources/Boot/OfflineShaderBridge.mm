// Objective-C++ bridge for 100% offline on-device Switch shader translation and Metal 4 PSO pre-baking.
// - Lazily initializes static CPython 3.13 ONCE on first call (never during gameplay boot_env()).
// - Exposes built-in Python module `_nx18_native` wrapping NativeAOT `nx18_xlate_batch`,
//   `nx18_spvc_compile_msl`, `nx18_spvc_compile_glsl450`, progress callbacks, and `DMSH_CHAIN`.
// - Phase 2 optionally pre-bakes unspecialized Metal 4 pulling PSOs from `msl/b-<DMSH_CHAIN>.img`
//   and `dm/shader_pairs.tsv` into `<game_dir>/pso_archive/pb0_offline.bin` (plus `.mtl4a` hardlink).
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "nx18_offline_shaders.h"

static void write_err_msg(char *buf, size_t cap, const char *msg) {
    if (!buf || cap == 0) return;
    snprintf(buf, cap, "%s", msg ? msg : "unknown error");
}

#ifdef NX18_HAS_OFFLINE_SHADERS

#define PY_SSIZE_T_CLEAN
#include <Python.h>

#include "dmsh_chain.h"
#include "nx18_capstone_py.h"
#include "nx18_ios_codecs.h"
#include "nx18_spvc.h"
#include "nx18_xlate.h"

extern "C" {
void *nx18_offline_romfs_open(const char *path);
void nx18_offline_romfs_close(void *handle);
int nx18_offline_romfs_read_file(void *handle, const char *name, void **out_buf, size_t *out_len);
int dm_yaz0(const unsigned char *s, size_t len, unsigned char *out, size_t n);
int dm_lzham_decompress(const uint8_t *src, size_t src_len, uint8_t *dst, size_t *dst_len, uint32_t dict_size_log2, uint32_t flags);
}

namespace {

constexpr size_t kXlateErrLogCap = 256u * 1024u;
constexpr size_t kSpvcErrCap = 8192u;
constexpr NSUInteger kCoverPairLimit = 512u;
constexpr NSUInteger kPrebakePairCap = 2048u;
constexpr NSUInteger kPrebakeLibCacheSize = 64u;

pthread_mutex_t g_offline_mu = PTHREAD_MUTEX_INITIALIZER;
pthread_mutex_t g_progress_mu = PTHREAD_MUTEX_INITIALIZER;

struct OfflineProgressState {
    nx18_progress_cb cb;
    void *ctx;
    double scale;
};

OfflineProgressState g_progress = {nullptr, nullptr, 1.0};
bool g_py_initialized = false;

void emit_progress(const char *stage, double fraction) {
    nx18_progress_cb cb = nullptr;
    void *ctx = nullptr;
    pthread_mutex_lock(&g_progress_mu);
    cb = g_progress.cb;
    ctx = g_progress.ctx;
    pthread_mutex_unlock(&g_progress_mu);
    if (!cb) return;
    if (fraction < 0.0) fraction = 0.0;
    if (fraction > 1.0) fraction = 1.0;
    cb(stage ? stage : "Translating shaders...", fraction, ctx);
}

// MARK: - Built-in CPython module `_nx18_native`

PyObject *py_xlate_batch(PyObject * /*self*/, PyObject *args) {
    const char *job_json_path = nullptr;
    const char *out_dir = nullptr;
    if (!PyArg_ParseTuple(args, "ss", &job_json_path, &out_dir)) {
        return nullptr;
    }

    char *err_log = static_cast<char *>(calloc(1, kXlateErrLogCap));
    if (!err_log) {
        return PyErr_NoMemory();
    }

    int rc = -1;
    Py_BEGIN_ALLOW_THREADS
    rc = nx18_xlate_batch(job_json_path, out_dir, err_log, kXlateErrLogCap);
    Py_END_ALLOW_THREADS

    PyObject *ret = Py_BuildValue("(is)", rc, err_log);
    free(err_log);
    return ret;
}

PyObject *py_spvc_msl(PyObject * /*self*/, PyObject *args) {
    Py_buffer spv{};
    int pad_frag_out = 0;
    int emit_wrap_ops = 1;
    if (!PyArg_ParseTuple(args, "y*|pp", &spv, &pad_frag_out, &emit_wrap_ops)) {
        return nullptr;
    }

    char *out_msl = nullptr;
    size_t out_len = 0;
    char err_buf[kSpvcErrCap];
    err_buf[0] = '\0';

    int rc = -1;
    Py_BEGIN_ALLOW_THREADS
    rc = nx18_spvc_compile_msl(
        static_cast<const uint8_t *>(spv.buf),
        static_cast<size_t>(spv.len),
        pad_frag_out ? 1 : 0,
        emit_wrap_ops ? 1 : 0,
        &out_msl,
        &out_len,
        err_buf,
        sizeof(err_buf)
    );
    Py_END_ALLOW_THREADS

    PyBuffer_Release(&spv);

    if (rc != 0 || !out_msl) {
        if (out_msl) nx18_spvc_free(out_msl);
        PyErr_SetString(
            PyExc_RuntimeError,
            err_buf[0] ? err_buf : "nx18_spvc_compile_msl failed"
        );
        return nullptr;
    }

    PyObject *result = PyUnicode_FromStringAndSize(out_msl, static_cast<Py_ssize_t>(out_len));
    nx18_spvc_free(out_msl);
    return result;
}

PyObject *py_spvc_glsl450(PyObject * /*self*/, PyObject *args) {
    Py_buffer spv{};
    if (!PyArg_ParseTuple(args, "y*", &spv)) {
        return nullptr;
    }

    char *out_glsl = nullptr;
    size_t out_len = 0;
    char err_buf[kSpvcErrCap];
    err_buf[0] = '\0';

    int rc = -1;
    Py_BEGIN_ALLOW_THREADS
    rc = nx18_spvc_compile_glsl450(
        static_cast<const uint8_t *>(spv.buf),
        static_cast<size_t>(spv.len),
        &out_glsl,
        &out_len,
        err_buf,
        sizeof(err_buf)
    );
    Py_END_ALLOW_THREADS

    PyBuffer_Release(&spv);

    if (rc != 0 || !out_glsl) {
        if (out_glsl) nx18_spvc_free(out_glsl);
        PyErr_SetString(
            PyExc_RuntimeError,
            err_buf[0] ? err_buf : "nx18_spvc_compile_glsl450 failed"
        );
        return nullptr;
    }

    PyObject *result = PyUnicode_FromStringAndSize(out_glsl, static_cast<Py_ssize_t>(out_len));
    nx18_spvc_free(out_glsl);
    return result;
}

PyObject *py_progress(PyObject * /*self*/, PyObject *args) {
    const char *stage = nullptr;
    long long done = 0;
    long long total = 0;
    if (!PyArg_ParseTuple(args, "sLL", &stage, &done, &total)) {
        return nullptr;
    }

    double frac = 0.0;
    if (total > 0) {
        frac = static_cast<double>(done) / static_cast<double>(total);
        if (frac < 0.0) frac = 0.0;
        if (frac > 1.0) frac = 1.0;
    }

    nx18_progress_cb cb = nullptr;
    void *ctx = nullptr;
    double scale = 1.0;
    pthread_mutex_lock(&g_progress_mu);
    cb = g_progress.cb;
    ctx = g_progress.ctx;
    scale = g_progress.scale;
    pthread_mutex_unlock(&g_progress_mu);

    if (cb) {
        const double mapped = frac * scale;
        Py_BEGIN_ALLOW_THREADS
        cb(stage ? stage : "Translating shaders...", mapped, ctx);
        Py_END_ALLOW_THREADS
    }

    Py_RETURN_NONE;
}

PyObject *py_chain_version(PyObject * /*self*/, PyObject * /*args*/) {
    return PyUnicode_FromString(DMSH_CHAIN);
}

PyObject *py_nso_scan_bytes(PyObject * /*self*/, PyObject *args) {
    Py_buffer buf{};
    if (!PyArg_ParseTuple(args, "y*", &buf)) return nullptr;
    uint8_t *out_buf = nullptr;
    size_t out_len = 0;
    char err_buf[512];
    err_buf[0] = '\0';
    int rc = -1;
    Py_BEGIN_ALLOW_THREADS
    rc = nx18_nso_scan_in_process(
        static_cast<const uint8_t *>(buf.buf),
        static_cast<size_t>(buf.len),
        &out_buf,
        &out_len,
        err_buf,
        sizeof(err_buf)
    );
    Py_END_ALLOW_THREADS
    PyBuffer_Release(&buf);
    if (rc != 0 || !out_buf) {
        if (out_buf) nx18_free_bytes(out_buf, out_len);
        PyErr_SetString(PyExc_RuntimeError, err_buf[0] ? err_buf : "nx18_nso_scan_in_process failed");
        return nullptr;
    }
    PyObject *res = PyBytes_FromStringAndSize(reinterpret_cast<const char *>(out_buf), static_cast<Py_ssize_t>(out_len));
    nx18_free_bytes(out_buf, out_len);
    return res;
}

PyObject *py_spv_single_lane(PyObject * /*self*/, PyObject *args) {
    Py_buffer spv{};
    if (!PyArg_ParseTuple(args, "y*", &spv)) return nullptr;
    uint8_t *out_buf = nullptr;
    size_t out_len = 0;
    int changed = 0;
    char err_buf[512];
    err_buf[0] = '\0';
    int rc = -1;
    Py_BEGIN_ALLOW_THREADS
    rc = nx18_spv_single_lane_in_process(
        static_cast<const uint8_t *>(spv.buf),
        static_cast<size_t>(spv.len),
        &out_buf,
        &out_len,
        &changed,
        err_buf,
        sizeof(err_buf)
    );
    Py_END_ALLOW_THREADS
    PyBuffer_Release(&spv);
    if (rc != 0) {
        if (out_buf) nx18_free_bytes(out_buf, out_len);
        PyErr_SetString(PyExc_RuntimeError, err_buf[0] ? err_buf : "nx18_spv_single_lane_in_process failed");
        return nullptr;
    }
    if (!changed || !out_buf) {
        if (out_buf) nx18_free_bytes(out_buf, out_len);
        Py_RETURN_NONE;
    }
    PyObject *res = PyBytes_FromStringAndSize(reinterpret_cast<const char *>(out_buf), static_cast<Py_ssize_t>(out_len));
    nx18_free_bytes(out_buf, out_len);
    return res;
}

PyObject *py_spv_flatten_sets(PyObject * /*self*/, PyObject *args) {
    Py_buffer spv{};
    if (!PyArg_ParseTuple(args, "y*", &spv)) return nullptr;
    uint8_t *out_buf = nullptr;
    size_t out_len = 0;
    char err_buf[512];
    err_buf[0] = '\0';
    int rc = -1;
    Py_BEGIN_ALLOW_THREADS
    rc = nx18_spv_flatten_sets_in_process(
        static_cast<const uint8_t *>(spv.buf),
        static_cast<size_t>(spv.len),
        &out_buf,
        &out_len,
        err_buf,
        sizeof(err_buf)
    );
    Py_END_ALLOW_THREADS
    PyBuffer_Release(&spv);
    if (rc != 0 || !out_buf) {
        if (out_buf) nx18_free_bytes(out_buf, out_len);
        PyErr_SetString(PyExc_ValueError, err_buf[0] ? err_buf : "nx18_spv_flatten_sets_in_process failed");
        return nullptr;
    }
    PyObject *res = PyBytes_FromStringAndSize(reinterpret_cast<const char *>(out_buf), static_cast<Py_ssize_t>(out_len));
    nx18_free_bytes(out_buf, out_len);
    return res;
}

PyObject *py_spv_dce(PyObject * /*self*/, PyObject *args) {
    Py_buffer spv{};
    if (!PyArg_ParseTuple(args, "y*", &spv)) return nullptr;
    uint8_t *out_buf = nullptr;
    size_t out_len = 0;
    char err_buf[512];
    err_buf[0] = '\0';
    int rc = -1;
    Py_BEGIN_ALLOW_THREADS
    rc = nx18_spv_dce_in_process(
        static_cast<const uint8_t *>(spv.buf),
        static_cast<size_t>(spv.len),
        &out_buf,
        &out_len,
        err_buf,
        sizeof(err_buf)
    );
    Py_END_ALLOW_THREADS
    PyBuffer_Release(&spv);
    if (rc != 0 || !out_buf) {
        if (out_buf) nx18_free_bytes(out_buf, out_len);
        PyErr_SetString(PyExc_RuntimeError, err_buf[0] ? err_buf : "nx18_spv_dce_in_process failed");
        return nullptr;
    }
    PyObject *res = PyBytes_FromStringAndSize(reinterpret_cast<const char *>(out_buf), static_cast<Py_ssize_t>(out_len));
    nx18_free_bytes(out_buf, out_len);
    return res;
}

bool parse_py_size_strict(PyObject *obj, size_t *out, const char *name) {
    PyObject *idx = PyNumber_Index(obj);
    if (!idx) return false;
    size_t val = PyLong_AsSize_t(idx);
    Py_DECREF(idx);
    if (val == static_cast<size_t>(-1) && PyErr_Occurred()) {
        if (PyErr_ExceptionMatches(PyExc_OverflowError)) {
            PyErr_Format(PyExc_ValueError, "%s out of size_t range", name);
        }
        return false;
    }
    *out = val;
    return true;
}

bool parse_py_u64_strict(PyObject *obj, uint64_t *out, const char *name) {
    PyObject *idx = PyNumber_Index(obj);
    if (!idx) return false;
    unsigned long long val = PyLong_AsUnsignedLongLong(idx);
    Py_DECREF(idx);
    if (val == static_cast<unsigned long long>(-1) && PyErr_Occurred()) {
        if (PyErr_ExceptionMatches(PyExc_OverflowError)) {
            PyErr_Format(PyExc_ValueError, "%s out of u64 range", name);
        }
        return false;
    }
    *out = static_cast<uint64_t>(val);
    return true;
}

bool parse_py_u32_strict(PyObject *obj, uint32_t *out, const char *name) {
    uint64_t val = 0;
    if (!parse_py_u64_strict(obj, &val, name)) return false;
    if (val > UINT32_MAX) {
        PyErr_Format(PyExc_ValueError, "%s out of u32 range", name);
        return false;
    }
    *out = static_cast<uint32_t>(val);
    return true;
}

bool parse_py_u8_strict(PyObject *obj, uint8_t *out, const char *name) {
    uint64_t val = 0;
    if (!parse_py_u64_strict(obj, &val, name)) return false;
    if (val > UINT8_MAX) {
        PyErr_Format(PyExc_ValueError, "%s out of u8 range", name);
        return false;
    }
    *out = static_cast<uint8_t>(val);
    return true;
}

PyObject *py_mesh_optimize_u16(PyObject * /*self*/, PyObject *args) {
    Py_buffer idx{};
    PyObject *vcount_obj = nullptr;
    if (!PyArg_ParseTuple(args, "y*O", &idx, &vcount_obj)) return nullptr;
    size_t vertex_count = 0;
    if (!parse_py_size_strict(vcount_obj, &vertex_count, "vertex_count")) {
        PyBuffer_Release(&idx);
        return nullptr;
    }
    uint8_t *out_buf = nullptr;
    size_t out_len = 0;
    char err_buf[512];
    err_buf[0] = '\0';
    int rc = -1;
    Py_BEGIN_ALLOW_THREADS
    rc = nx18_mesh_optimize_u16_in_process(
        static_cast<const uint8_t *>(idx.buf),
        static_cast<size_t>(idx.len),
        vertex_count,
        &out_buf,
        &out_len,
        err_buf,
        sizeof(err_buf)
    );
    Py_END_ALLOW_THREADS
    PyBuffer_Release(&idx);
    if (rc != 0 || (out_len > 0 && !out_buf)) {
        if (out_buf) nx18_free_bytes(out_buf, out_len);
        PyErr_SetString(PyExc_ValueError, err_buf[0] ? err_buf : "nx18_mesh_optimize_u16_in_process failed");
        return nullptr;
    }
    PyObject *res = PyBytes_FromStringAndSize(
        out_buf ? reinterpret_cast<const char *>(out_buf) : "",
        static_cast<Py_ssize_t>(out_len)
    );
    if (out_buf) nx18_free_bytes(out_buf, out_len);
    return res;
}

PyObject *py_mesh_unstripify_u32(PyObject * /*self*/, PyObject *args) {
    Py_buffer strip{};
    PyObject *restart_obj = nullptr;
    if (!PyArg_ParseTuple(args, "y*|O", &strip, &restart_obj)) return nullptr;
    uint32_t restart_index = 0;
    if (restart_obj && !parse_py_u32_strict(restart_obj, &restart_index, "restart_index")) {
        PyBuffer_Release(&strip);
        return nullptr;
    }
    uint8_t *out_buf = nullptr;
    size_t out_len = 0;
    char err_buf[512];
    err_buf[0] = '\0';
    int rc = -1;
    Py_BEGIN_ALLOW_THREADS
    rc = nx18_mesh_unstripify_u32_in_process(
        static_cast<const uint8_t *>(strip.buf),
        static_cast<size_t>(strip.len),
        restart_index,
        &out_buf,
        &out_len,
        err_buf,
        sizeof(err_buf)
    );
    Py_END_ALLOW_THREADS
    PyBuffer_Release(&strip);
    if (rc != 0 || (out_len > 0 && !out_buf)) {
        if (out_buf) nx18_free_bytes(out_buf, out_len);
        PyErr_SetString(PyExc_ValueError, err_buf[0] ? err_buf : "nx18_mesh_unstripify_u32_in_process failed");
        return nullptr;
    }
    PyObject *res = PyBytes_FromStringAndSize(
        out_buf ? reinterpret_cast<const char *>(out_buf) : "",
        static_cast<Py_ssize_t>(out_len)
    );
    if (out_buf) nx18_free_bytes(out_buf, out_len);
    return res;
}

PyObject *py_arm64_disasm(PyObject * /*self*/, PyObject *args) {
    Py_buffer code{};
    PyObject *base_obj = nullptr;
    if (!PyArg_ParseTuple(args, "y*|O", &code, &base_obj)) return nullptr;
    uint64_t base_addr = 0;
    if (base_obj && !parse_py_u64_strict(base_obj, &base_addr, "base_addr")) {
        PyBuffer_Release(&code);
        return nullptr;
    }
    uint8_t *out_buf = nullptr;
    size_t out_len = 0;
    char err_buf[512];
    err_buf[0] = '\0';
    int rc = -1;
    Py_BEGIN_ALLOW_THREADS
    rc = nx18_arm64_disasm_in_process(
        static_cast<const uint8_t *>(code.buf),
        static_cast<size_t>(code.len),
        base_addr,
        &out_buf,
        &out_len,
        err_buf,
        sizeof(err_buf)
    );
    Py_END_ALLOW_THREADS
    PyBuffer_Release(&code);
    if (rc != 0 || !out_buf) {
        if (out_buf) nx18_free_bytes(out_buf, out_len);
        PyErr_SetString(PyExc_ValueError, err_buf[0] ? err_buf : "nx18_arm64_disasm_in_process failed");
        return nullptr;
    }
    PyObject *res = PyBytes_FromStringAndSize(reinterpret_cast<const char *>(out_buf), static_cast<Py_ssize_t>(out_len));
    nx18_free_bytes(out_buf, out_len);
    return res;
}

PyObject *py_arm64_rename_x18_word(PyObject * /*self*/, PyObject *args) {
    PyObject *word_obj = nullptr;
    PyObject *new_reg_obj = nullptr;
    if (!PyArg_ParseTuple(args, "OO", &word_obj, &new_reg_obj)) return nullptr;
    uint32_t word = 0;
    uint8_t new_reg = 0;
    if (!parse_py_u32_strict(word_obj, &word, "word") ||
        !parse_py_u8_strict(new_reg_obj, &new_reg, "new_reg_index")) {
        return nullptr;
    }
    uint32_t out_word = word;
    int changed = 0;
    char err_buf[512];
    err_buf[0] = '\0';
    int rc = -1;
    Py_BEGIN_ALLOW_THREADS
    rc = nx18_arm64_rename_x18_word(
        word,
        new_reg,
        &out_word,
        &changed,
        err_buf,
        sizeof(err_buf)
    );
    Py_END_ALLOW_THREADS
    if (rc != 0) {
        PyErr_SetString(PyExc_ValueError, err_buf[0] ? err_buf : "nx18_arm64_rename_x18_word failed");
        return nullptr;
    }
    if (!changed) {
        Py_RETURN_NONE;
    }
    return PyLong_FromUnsignedLong(static_cast<unsigned long>(out_word));
}

PyObject *py_lz4_block_decompress(PyObject * /*self*/, PyObject *args) {
    Py_buffer src{};
    unsigned long long out_cap = 0;
    Py_buffer dict{};
    dict.buf = nullptr; dict.len = 0;
    int has_dict = 0;
    if (!PyArg_ParseTuple(args, "y*K|y*", &src, &out_cap, &dict)) return nullptr;
    has_dict = (dict.buf != nullptr);
    PyObject *out_obj = PyBytes_FromStringAndSize(nullptr, static_cast<Py_ssize_t>(out_cap));
    if (!out_obj) {
        PyBuffer_Release(&src);
        if (has_dict) PyBuffer_Release(&dict);
        return nullptr;
    }
    size_t out_len = 0;
    char err_buf[256]; err_buf[0] = '\0';
    int rc = nx18_lz4_block_decompress(
        static_cast<const uint8_t *>(src.buf), static_cast<size_t>(src.len),
        reinterpret_cast<uint8_t *>(PyBytes_AS_STRING(out_obj)), static_cast<size_t>(out_cap),
        has_dict ? static_cast<const uint8_t *>(dict.buf) : nullptr,
        has_dict ? static_cast<size_t>(dict.len) : 0,
        &out_len, err_buf, sizeof(err_buf)
    );
    PyBuffer_Release(&src);
    if (has_dict) PyBuffer_Release(&dict);
    if (rc != 0) {
        Py_DECREF(out_obj);
        PyErr_SetString(PyExc_ValueError, err_buf[0] ? err_buf : "lz4 block decompress failed");
        return nullptr;
    }
    if (out_len < out_cap) {
        _PyBytes_Resize(&out_obj, static_cast<Py_ssize_t>(out_len));
    }
    return out_obj;
}

PyObject *py_lz4_frame_decompress(PyObject * /*self*/, PyObject *args) {
    Py_buffer src{};
    if (!PyArg_ParseTuple(args, "y*", &src)) return nullptr;
    uint8_t *out_buf = nullptr;
    size_t out_len = 0;
    char err_buf[256]; err_buf[0] = '\0';
    int rc = nx18_lz4_frame_decompress(
        static_cast<const uint8_t *>(src.buf), static_cast<size_t>(src.len),
        &out_buf, &out_len, err_buf, sizeof(err_buf)
    );
    PyBuffer_Release(&src);
    if (rc != 0 || !out_buf) {
        free(out_buf);
        PyErr_SetString(PyExc_ValueError, err_buf[0] ? err_buf : "lz4 frame decompress failed");
        return nullptr;
    }
    PyObject *res = PyBytes_FromStringAndSize(reinterpret_cast<const char *>(out_buf), static_cast<Py_ssize_t>(out_len));
    free(out_buf);
    return res;
}

PyObject *py_lzma_raw_decompress(PyObject * /*self*/, PyObject *args) {
    Py_buffer src{};
    unsigned long long max_output = 0;
    unsigned int lc = 3, lp = 0, pb = 2, dict_size = 1u << 23;
    if (!PyArg_ParseTuple(args, "y*KIIII", &src, &max_output, &lc, &lp, &pb, &dict_size)) return nullptr;
    uint8_t *out_buf = nullptr;
    size_t out_len = 0;
    char err_buf[256]; err_buf[0] = '\0';
    int rc = nx18_lzma_raw_decompress_alloc(
        static_cast<const uint8_t *>(src.buf), static_cast<size_t>(src.len),
        static_cast<size_t>(max_output),
        lc, lp, pb, dict_size,
        &out_buf, &out_len, err_buf, sizeof(err_buf)
    );
    PyBuffer_Release(&src);
    if (rc != 0 || !out_buf) {
        free(out_buf);
        PyErr_SetString(PyExc_ValueError, err_buf[0] ? err_buf : "lzma raw decompress failed");
        return nullptr;
    }
    PyObject *res = PyBytes_FromStringAndSize(reinterpret_cast<const char *>(out_buf), static_cast<Py_ssize_t>(out_len));
    free(out_buf);
    return res;
}

PyObject *py_lzo1x_decompress(PyObject * /*self*/, PyObject *args) {
    Py_buffer src{};
    unsigned long long out_len = 0;
    if (!PyArg_ParseTuple(args, "y*K", &src, &out_len)) return nullptr;
    PyObject *out_obj = PyBytes_FromStringAndSize(nullptr, static_cast<Py_ssize_t>(out_len));
    if (!out_obj) { PyBuffer_Release(&src); return nullptr; }
    size_t got = 0;
    int rc = nx18_lzo1x_decompress_safe(
        static_cast<const uint8_t *>(src.buf), static_cast<size_t>(src.len),
        reinterpret_cast<uint8_t *>(PyBytes_AS_STRING(out_obj)), static_cast<size_t>(out_len),
        &got
    );
    PyBuffer_Release(&src);
    if (rc != 0 || got != out_len) {
        Py_DECREF(out_obj);
        PyErr_Format(PyExc_ValueError, "LZO1X returned %d and %#zx bytes, expected %#llx", rc, got, out_len);
        return nullptr;
    }
    return out_obj;
}

PyObject *py_aes_decrypt(PyObject * /*self*/, PyObject *args) {
    Py_buffer key{};
    Py_buffer data{};
    PyObject *iv_obj = Py_None;
    if (!PyArg_ParseTuple(args, "y*y*|O", &key, &data, &iv_obj)) return nullptr;
    Py_buffer iv{};
    int has_iv = 0;
    if (iv_obj != Py_None) {
        if (PyObject_GetBuffer(iv_obj, &iv, PyBUF_SIMPLE) != 0) {
            PyBuffer_Release(&key);
            PyBuffer_Release(&data);
            return nullptr;
        }
        has_iv = 1;
        if (iv.len != 16) {
            PyBuffer_Release(&key);
            PyBuffer_Release(&data);
            PyBuffer_Release(&iv);
            PyErr_SetString(PyExc_ValueError, "invalid AES IV length");
            return nullptr;
        }
    }
    PyObject *out_obj = PyBytes_FromStringAndSize(nullptr, data.len);
    if (!out_obj) {
        PyBuffer_Release(&key);
        PyBuffer_Release(&data);
        if (has_iv) PyBuffer_Release(&iv);
        return nullptr;
    }
    char err_buf[256]; err_buf[0] = '\0';
    int rc = nx18_aes_decrypt(
        static_cast<const uint8_t *>(key.buf), static_cast<size_t>(key.len),
        static_cast<const uint8_t *>(data.buf), static_cast<size_t>(data.len),
        has_iv ? static_cast<const uint8_t *>(iv.buf) : nullptr, has_iv,
        reinterpret_cast<uint8_t *>(PyBytes_AS_STRING(out_obj)),
        err_buf, sizeof(err_buf)
    );
    PyBuffer_Release(&key);
    PyBuffer_Release(&data);
    if (has_iv) PyBuffer_Release(&iv);
    if (rc != 0) {
        Py_DECREF(out_obj);
        PyErr_SetString(PyExc_ValueError, err_buf[0] ? err_buf : "aes_decrypt failed");
        return nullptr;
    }
    return out_obj;
}

PyObject *py_aes_ctr_crypt_offset(PyObject * /*self*/, PyObject *args) {
    Py_buffer key{};
    Py_buffer iv_prefix{};
    unsigned long long byte_offset = 0;
    Py_buffer data{};
    if (!PyArg_ParseTuple(args, "y*y*Ky*", &key, &iv_prefix, &byte_offset, &data)) return nullptr;
    if (key.len != 16 || iv_prefix.len != 8) {
        PyBuffer_Release(&key);
        PyBuffer_Release(&iv_prefix);
        PyBuffer_Release(&data);
        PyErr_SetString(PyExc_ValueError, "invalid AES-128-CTR key or iv_prefix length");
        return nullptr;
    }
    PyObject *out_obj = PyBytes_FromStringAndSize(nullptr, data.len);
    if (!out_obj) {
        PyBuffer_Release(&key);
        PyBuffer_Release(&iv_prefix);
        PyBuffer_Release(&data);
        return nullptr;
    }
    char err_buf[256]; err_buf[0] = '\0';
    int rc = nx18_aes128_ctr_crypt_offset(
        static_cast<const uint8_t *>(key.buf),
        static_cast<const uint8_t *>(iv_prefix.buf),
        static_cast<uint64_t>(byte_offset),
        static_cast<const uint8_t *>(data.buf),
        static_cast<size_t>(data.len),
        reinterpret_cast<uint8_t *>(PyBytes_AS_STRING(out_obj)),
        err_buf, sizeof(err_buf)
    );
    PyBuffer_Release(&key);
    PyBuffer_Release(&iv_prefix);
    PyBuffer_Release(&data);
    if (rc != 0) {
        Py_DECREF(out_obj);
        PyErr_SetString(PyExc_ValueError, err_buf[0] ? err_buf : "aes_ctr_crypt_offset failed");
        return nullptr;
    }
    return out_obj;
}

PyObject *py_zstd_decompress(PyObject * /*self*/, PyObject *args) {
    Py_buffer src{};
    Py_buffer dict{};
    dict.buf = nullptr; dict.len = 0;
    unsigned long long max_output = 0;
    if (!PyArg_ParseTuple(args, "y*|y*K", &src, &dict, &max_output)) return nullptr;
    int has_dict = (dict.buf != nullptr);
    uint8_t *out_buf = nullptr;
    size_t out_len = 0;
    char err_buf[256]; err_buf[0] = '\0';
    int rc = nx18_zstd_decompress_alloc(
        static_cast<const uint8_t *>(src.buf), static_cast<size_t>(src.len),
        has_dict ? static_cast<const uint8_t *>(dict.buf) : nullptr,
        has_dict ? static_cast<size_t>(dict.len) : 0,
        static_cast<size_t>(max_output),
        &out_buf, &out_len, err_buf, sizeof(err_buf)
    );
    PyBuffer_Release(&src);
    if (has_dict) PyBuffer_Release(&dict);
    if (rc != 0 || !out_buf) {
        free(out_buf);
        PyErr_SetString(PyExc_ValueError, err_buf[0] ? err_buf : "zstd decompress failed");
        return nullptr;
    }
    PyObject *res = PyBytes_FromStringAndSize(reinterpret_cast<const char *>(out_buf), static_cast<Py_ssize_t>(out_len));
    free(out_buf);
    return res;
}

void zstd_stream_capsule_destructor(PyObject *cap) {
    auto *st = static_cast<nx18_zstd_stream_t *>(PyCapsule_GetPointer(cap, "nx18.zstd_stream"));
    if (st) nx18_zstd_stream_free(st);
}

PyObject *py_zstd_stream_new(PyObject * /*self*/, PyObject *args) {
    Py_buffer dict{};
    dict.buf = nullptr; dict.len = 0;
    if (!PyArg_ParseTuple(args, "|y*", &dict)) return nullptr;
    int has_dict = (dict.buf != nullptr);
    char err_buf[256]; err_buf[0] = '\0';
    nx18_zstd_stream_t *st = nx18_zstd_stream_new(
        has_dict ? static_cast<const uint8_t *>(dict.buf) : nullptr,
        has_dict ? static_cast<size_t>(dict.len) : 0,
        err_buf, sizeof(err_buf)
    );
    if (has_dict) PyBuffer_Release(&dict);
    if (!st) {
        PyErr_SetString(PyExc_ValueError, err_buf[0] ? err_buf : "zstd_stream_new failed");
        return nullptr;
    }
    PyObject *cap = PyCapsule_New(st, "nx18.zstd_stream", zstd_stream_capsule_destructor);
    if (!cap) {
        nx18_zstd_stream_free(st);
        return nullptr;
    }
    return cap;
}

PyObject *py_zstd_stream_decompress(PyObject * /*self*/, PyObject *args) {
    PyObject *cap = nullptr;
    Py_buffer data{};
    long long max_length = -1;
    if (!PyArg_ParseTuple(args, "Oy*|L", &cap, &data, &max_length)) return nullptr;
    auto *st = static_cast<nx18_zstd_stream_t *>(PyCapsule_GetPointer(cap, "nx18.zstd_stream"));
    if (!st) {
        PyBuffer_Release(&data);
        return nullptr;
    }
    uint8_t *out_buf = nullptr;
    size_t out_len = 0;
    int eof = 0;
    int needs_input = 0;
    char err_buf[256]; err_buf[0] = '\0';
    int rc = nx18_zstd_stream_decompress(
        st,
        static_cast<const uint8_t *>(data.buf), static_cast<size_t>(data.len),
        static_cast<int64_t>(max_length),
        &out_buf, &out_len, &eof, &needs_input, err_buf, sizeof(err_buf)
    );
    PyBuffer_Release(&data);
    if (rc != 0 || !out_buf) {
        free(out_buf);
        PyErr_SetString(PyExc_ValueError, err_buf[0] ? err_buf : "zstd_stream_decompress failed");
        return nullptr;
    }
    PyObject *res_bytes = PyBytes_FromStringAndSize(reinterpret_cast<const char *>(out_buf), static_cast<Py_ssize_t>(out_len));
    free(out_buf);
    if (!res_bytes) return nullptr;
    PyObject *eof_obj = PyBool_FromLong(eof);
    PyObject *needs_obj = PyBool_FromLong(needs_input);
    PyObject *tup = PyTuple_New(3);
    if (!tup || !eof_obj || !needs_obj) {
        Py_DECREF(res_bytes);
        Py_XDECREF(eof_obj);
        Py_XDECREF(needs_obj);
        Py_XDECREF(tup);
        return nullptr;
    }
    PyTuple_SET_ITEM(tup, 0, res_bytes);
    PyTuple_SET_ITEM(tup, 1, eof_obj);
    PyTuple_SET_ITEM(tup, 2, needs_obj);
    return tup;
}

PyObject *py_yaz0_decompress(PyObject * /*self*/, PyObject *args) {
    Py_buffer src{};
    unsigned long long out_len = 0;
    if (!PyArg_ParseTuple(args, "y*K", &src, &out_len)) return nullptr;
    PyObject *out_obj = PyBytes_FromStringAndSize(nullptr, static_cast<Py_ssize_t>(out_len));
    if (!out_obj) { PyBuffer_Release(&src); return nullptr; }
    int rc = dm_yaz0(
        static_cast<const unsigned char *>(src.buf),
        static_cast<size_t>(src.len),
        reinterpret_cast<unsigned char *>(PyBytes_AS_STRING(out_obj)),
        static_cast<size_t>(out_len)
    );
    PyBuffer_Release(&src);
    if (rc != 0) {
        Py_DECREF(out_obj);
        return Py_BuildValue("(iy)", rc, "");
    }
    PyObject *rc_obj = PyLong_FromLong(0);
    PyObject *res = PyTuple_New(2);
    if (!res || !rc_obj) {
        Py_DECREF(out_obj);
        Py_XDECREF(rc_obj);
        Py_XDECREF(res);
        return nullptr;
    }
    PyTuple_SET_ITEM(res, 0, rc_obj);
    PyTuple_SET_ITEM(res, 1, out_obj);
    return res;
}

PyObject *py_lzham_decompress(PyObject * /*self*/, PyObject *args) {
    Py_buffer src{};
    unsigned long long out_len = 0;
    unsigned int dict_log2 = 15;
    unsigned int flags = 6;
    if (!PyArg_ParseTuple(args, "y*K|II", &src, &out_len, &dict_log2, &flags)) return nullptr;
    PyObject *out_obj = PyBytes_FromStringAndSize(nullptr, static_cast<Py_ssize_t>(out_len));
    if (!out_obj) { PyBuffer_Release(&src); return nullptr; }
    size_t got = static_cast<size_t>(out_len);
    int rc = dm_lzham_decompress(
        static_cast<const uint8_t *>(src.buf), static_cast<size_t>(src.len),
        reinterpret_cast<uint8_t *>(PyBytes_AS_STRING(out_obj)), &got,
        dict_log2, flags
    );
    PyBuffer_Release(&src);
    if (rc == 3 && got < out_len) {
        if (_PyBytes_Resize(&out_obj, static_cast<Py_ssize_t>(got)) != 0 || !out_obj) {
            Py_XDECREF(out_obj);
            return nullptr;
        }
    }
    PyObject *rc_obj = PyLong_FromLong(rc);
    PyObject *res = PyTuple_New(2);
    if (!res || !rc_obj) {
        Py_DECREF(out_obj);
        Py_XDECREF(rc_obj);
        Py_XDECREF(res);
        return nullptr;
    }
    PyTuple_SET_ITEM(res, 0, rc_obj);
    PyTuple_SET_ITEM(res, 1, out_obj);
    return res;
}

PyMethodDef g_nx18_native_methods[] = {
    {"xlate_batch", py_xlate_batch, METH_VARARGS, "Translate a Switch shader batch JSON to SPIR-V."},
    {"spvc_msl", py_spvc_msl, METH_VARARGS, "Compile SPIR-V bytes to MSL 3.2/4.1 source."},
    {"spvc_glsl450", py_spvc_glsl450, METH_VARARGS, "Compile SPIR-V bytes to GLSL 450 source."},
    {"progress", py_progress, METH_VARARGS, "Report offline shader build progress."},
    {"chain_version", py_chain_version, METH_NOARGS, "Return compiled-in DMSH_CHAIN string."},
    {"nso_scan_bytes", py_nso_scan_bytes, METH_VARARGS, "In-process Rust nso-scan over instruction bytes."},
    {"spv_single_lane", py_spv_single_lane, METH_VARARGS, "In-process rspirv single-lane subgroup lowering for VS/DS."},
    {"spv_flatten_sets", py_spv_flatten_sets, METH_VARARGS, "In-process rspirv geometry auxiliary descriptor set flattening."},
    {"spv_dce", py_spv_dce, METH_VARARGS, "In-process rspirv zero-CFG invariant-safe SPIR-V DCE."},
    {"mesh_optimize_u16", py_mesh_optimize_u16, METH_VARARGS, "In-process meshopt-rs vertex-cache optimization for u16 triangle indices."},
    {"mesh_unstripify_u32", py_mesh_unstripify_u32, METH_VARARGS, "In-process meshopt-rs triangle strip unrolling for u32 indices."},
    {"arm64_disasm", py_arm64_disasm, METH_VARARGS, "In-process fARM64 AArch64 disassembler returning structured JSON."},
    {"arm64_rename_x18_word", py_arm64_rename_x18_word, METH_VARARGS, "In-process fARM64 semantic x18/w18 single-instruction renamer."},
    {"lz4_block_decompress", py_lz4_block_decompress, METH_VARARGS, "Decompress one LZ4 block."},
    {"lz4_frame_decompress", py_lz4_frame_decompress, METH_VARARGS, "Decompress one LZ4 frame."},
    {"lzma_raw_decompress", py_lzma_raw_decompress, METH_VARARGS, "Decompress one raw LZMA1 stream."},
    {"lzo1x_decompress", py_lzo1x_decompress, METH_VARARGS, "Safe LZO1X-1 decompressor."},
    {"aes_decrypt", py_aes_decrypt, METH_VARARGS, "CommonCrypto AES ECB/CBC decrypt."},
    {"aes_ctr_crypt_offset", py_aes_ctr_crypt_offset, METH_VARARGS, "CommonCrypto AES-128-CTR crypt at arbitrary byte offset."},
    {"zstd_decompress", py_zstd_decompress, METH_VARARGS, "Zstd decompress via linked libnx18_ios_host.a."},
    {"zstd_stream_new", py_zstd_stream_new, METH_VARARGS, "Create stateful single-frame Zstd stream decoder."},
    {"zstd_stream_decompress", py_zstd_stream_decompress, METH_VARARGS, "Decode bytes from a stateful Zstd stream."},
    {"yaz0_decompress", py_yaz0_decompress, METH_VARARGS, "Yaz0 decompress via dm_yaz0."},
    {"lzham_decompress", py_lzham_decompress, METH_VARARGS, "LZHAM decompress via dm_lzham_decompress."},
    {nullptr, nullptr, 0, nullptr},
};

PyModuleDef g_nx18_native_module = {
    PyModuleDef_HEAD_INIT,
    "_nx18_native",
    "Native iOS offline Switch shader translator & SPIRV-Cross bridge.",
    -1,
    g_nx18_native_methods,
    nullptr,
    nullptr,
    nullptr,
    nullptr,
};

PyMODINIT_FUNC PyInit__nx18_native(void) {
    PyObject *mod = PyModule_Create(&g_nx18_native_module);
    if (!mod) return nullptr;
    const char *ver = nx18_ios_core_version();
    const bool has_core = (ver != nullptr && strcmp(ver, "standalone-weak-stub") != 0);
    if (PyModule_AddObjectRef(mod, "has_rspirv", has_core ? Py_True : Py_False) < 0) {
        Py_DECREF(mod);
        return nullptr;
    }
    return mod;
}

bool append_search_path(PyConfig *config, const char *utf8_path, char *err_buf, size_t err_cap) {
    wchar_t *wide = Py_DecodeLocale(utf8_path, nullptr);
    if (!wide) {
        write_err_msg(err_buf, err_cap, "Failed to decode Python search path as UTF-8.");
        return false;
    }
    PyStatus st = PyWideStringList_Append(&config->module_search_paths, wide);
    PyMem_RawFree(wide);
    if (PyStatus_Exception(st)) {
        write_err_msg(err_buf, err_cap, st.err_msg ? st.err_msg : "Failed appending Python search path.");
        return false;
    }
    return true;
}

bool ensure_python_initialized_locked(const char *res_dir, char *err_buf, size_t err_cap) {
    if (g_py_initialized) return true;
    if (!res_dir || !res_dir[0]) {
        write_err_msg(err_buf, err_cap, "OfflineShaders bundle resource directory is missing.");
        return false;
    }

    char stdlib_zip[1024];
    char tools_dir[1024];
    int n1 = snprintf(stdlib_zip, sizeof(stdlib_zip), "%s/python313.zip", res_dir);
    int n2 = snprintf(tools_dir, sizeof(tools_dir), "%s/dmsh_py/tools", res_dir);
    if (n1 <= 0 || static_cast<size_t>(n1) >= sizeof(stdlib_zip) ||
        n2 <= 0 || static_cast<size_t>(n2) >= sizeof(tools_dir)) {
        write_err_msg(err_buf, err_cap, "OfflineShaders resource path is too long.");
        return false;
    }

    struct stat st{};
    if (stat(stdlib_zip, &st) != 0 || !S_ISREG(st.st_mode)) {
        char msg[1280];
        snprintf(msg, sizeof(msg), "Bundled Python stdlib missing: %s", stdlib_zip);
        write_err_msg(err_buf, err_cap, msg);
        return false;
    }
    if (stat(tools_dir, &st) != 0 || !S_ISDIR(st.st_mode)) {
        char msg[1280];
        snprintf(msg, sizeof(msg), "Bundled dmsh_py/tools missing: %s", tools_dir);
        write_err_msg(err_buf, err_cap, msg);
        return false;
    }

    if (PyImport_AppendInittab("_nx18_native", PyInit__nx18_native) != 0) {
        write_err_msg(err_buf, err_cap, "Failed to register built-in _nx18_native Python module.");
        return false;
    }
    if (nx18_capstone_register_inittab() != 0) {
        write_err_msg(err_buf, err_cap, "Failed to register built-in _nx18_capstone Python module.");
        return false;
    }

    PyPreConfig preconfig;
    PyPreConfig_InitIsolatedConfig(&preconfig);
    preconfig.utf8_mode = 1;
    PyStatus pre_status = Py_PreInitialize(&preconfig);
    if (PyStatus_Exception(pre_status)) {
        write_err_msg(err_buf, err_cap, pre_status.err_msg ? pre_status.err_msg : "Py_PreInitialize failed.");
        return false;
    }

    PyConfig config;
    PyConfig_InitIsolatedConfig(&config);
    config.write_bytecode = 0;
    config.install_signal_handlers = 0;
    config.use_environment = 0;
    config.user_site_directory = 0;
    config.site_import = 0;
    config.parse_argv = 0;
    config.module_search_paths_set = 1;

    PyStatus st_prog = PyConfig_SetBytesString(&config, &config.program_name, "nx18_beam_ios");
    if (PyStatus_Exception(st_prog)) {
        write_err_msg(err_buf, err_cap, st_prog.err_msg ? st_prog.err_msg : "PyConfig_SetBytesString failed.");
        PyConfig_Clear(&config);
        return false;
    }

    char shims_dir[1024];
    char dm_tools_dir[1024];
    char dm_gfx_tools_dir[1024];
    char dm_games_dir[1024];
    snprintf(shims_dir, sizeof(shims_dir), "%s/ios_shims", res_dir);
    snprintf(dm_tools_dir, sizeof(dm_tools_dir), "%s/dm_py/dm/tools", res_dir);
    snprintf(dm_gfx_tools_dir, sizeof(dm_gfx_tools_dir), "%s/dm_py/dm/gfx/tools", res_dir);
    snprintf(dm_games_dir, sizeof(dm_games_dir), "%s/dm_py/dm/games", res_dir);

    struct stat opt_st{};
    if (stat(shims_dir, &opt_st) == 0 && S_ISDIR(opt_st.st_mode)) {
        if (!append_search_path(&config, shims_dir, err_buf, err_cap)) {
            PyConfig_Clear(&config);
            return false;
        }
    }
    if (!append_search_path(&config, stdlib_zip, err_buf, err_cap) ||
        !append_search_path(&config, tools_dir, err_buf, err_cap)) {
        PyConfig_Clear(&config);
        return false;
    }
    const char *extra_dirs[] = {dm_tools_dir, dm_gfx_tools_dir, dm_games_dir};
    for (size_t i = 0; i < 3; i++) {
        const char *extra_dir = extra_dirs[i];
        if (stat(extra_dir, &opt_st) == 0 && S_ISDIR(opt_st.st_mode)) {
            if (!append_search_path(&config, extra_dir, err_buf, err_cap)) {
                PyConfig_Clear(&config);
                return false;
            }
        }
    }

    PyStatus status = Py_InitializeFromConfig(&config);
    PyConfig_Clear(&config);
    if (PyStatus_Exception(status)) {
        write_err_msg(err_buf, err_cap, status.err_msg ? status.err_msg : "Py_InitializeFromConfig failed.");
        return false;
    }

    // Release the initial thread's GIL so every subsequent call on any detached thread
    // can acquire/release cleanly with PyGILState_Ensure / PyGILState_Release.
    (void)PyEval_SaveThread();
    g_py_initialized = true;
    return true;
}

void format_python_exception_locked(char *err_buf, size_t err_cap) {
    if (!PyErr_Occurred()) {
        write_err_msg(err_buf, err_cap, "Python offline shader translation failed.");
        return;
    }
    PyObject *exc = PyErr_GetRaisedException();
    if (!exc) {
        write_err_msg(err_buf, err_cap, "Python offline shader translation failed (empty exception).");
        return;
    }

    bool wrote = false;
    PyObject *tb_mod = PyImport_ImportModule("traceback");
    if (tb_mod) {
        PyObject *fmt_fn = PyObject_GetAttrString(tb_mod, "format_exception");
        if (fmt_fn) {
            PyObject *lines = PyObject_CallOneArg(fmt_fn, exc);
            if (lines && PyList_Check(lines)) {
                PyObject *empty = PyUnicode_FromString("");
                PyObject *joined = empty ? PyUnicode_Join(empty, lines) : nullptr;
                Py_XDECREF(empty);
                if (joined) {
                    const char *utf8 = PyUnicode_AsUTF8(joined);
                    if (utf8 && utf8[0]) {
                        write_err_msg(err_buf, err_cap, utf8);
                        wrote = true;
                    }
                    Py_DECREF(joined);
                }
                Py_DECREF(lines);
            } else {
                Py_XDECREF(lines);
            }
            Py_DECREF(fmt_fn);
        }
        Py_DECREF(tb_mod);
    }

    if (!wrote) {
        PyObject *str_obj = PyObject_Str(exc);
        const char *utf8 = str_obj ? PyUnicode_AsUTF8(str_obj) : nullptr;
        write_err_msg(err_buf, err_cap, (utf8 && utf8[0]) ? utf8 : "Python offline shader exception.");
        Py_XDECREF(str_obj);
    }

    PyErr_Clear();
    Py_DECREF(exc);
}

// MARK: - Phase 2: On-device Metal 4 PSO archive pre-baking

NSData *read_msl_entry(void *img, NSString *folderPath, NSString *name) {
    if (!name.length) return nil;
    if (folderPath.length) {
        NSString *p = [folderPath stringByAppendingPathComponent:name];
        NSData *d = [NSData dataWithContentsOfFile:p];
        if (d) return d;
    }
    if (!img) return nil;
    void *buf = nullptr;
    size_t len = 0;
    if (nx18_offline_romfs_read_file(img, name.UTF8String, &buf, &len) != 0 || !buf || len == 0) {
        free(buf);
        return nil;
    }
    return [NSData dataWithBytesNoCopy:buf length:len freeWhenDone:YES];
}

NSArray<NSArray<NSString *> *> *parse_shader_pairs(NSString *txt) {
    if (!txt.length) return @[];
    NSMutableArray<NSArray<NSString *> *> *primary = [NSMutableArray array];
    NSMutableArray<NSArray<NSString *> *> *cover = [NSMutableArray array];
    NSMutableSet<NSString *> *seenPrimary = [NSMutableSet set];
    NSMutableSet<NSString *> *seenCover = [NSMutableSet set];
    bool inCover = false;

    for (NSString *rawLine in [txt componentsSeparatedByString:@"\n"]) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
        if (!line.length) continue;
        if ([line hasPrefix:@"#"]) {
            if ([line isEqualToString:@"# cover"] ||
                [line hasPrefix:@"# cover:"] ||
                [line hasPrefix:@"# cover "] ||
                [line hasPrefix:@"# cover\t"]) {
                inCover = true;
            } else if ([line hasPrefix:@"# kind:"]) {
                inCover = false;
            }
            continue;
        }
        NSArray<NSString *> *cols = [line componentsSeparatedByString:@"\t"];
        if (cols.count < 2 || !cols[0].length) continue;
        NSString *pairKey = [NSString stringWithFormat:@"%@\t%@", cols[0], cols[1]];
        if (inCover) {
            if (![seenCover containsObject:pairKey]) {
                [seenCover addObject:pairKey];
                [cover addObject:@[cols[0], cols[1]]];
            }
        } else {
            if (![seenPrimary containsObject:pairKey]) {
                [seenPrimary addObject:pairKey];
                [primary addObject:@[cols[0], cols[1]]];
            }
        }
    }

    // Match nvn_mtl.m pre_parse: skip # cover cross-product when it exceeds 512 pairs.
    if (cover.count > 0 && cover.count <= kCoverPairLimit) {
        for (NSArray<NSString *> *pair in cover) {
            NSString *pairKey = [NSString stringWithFormat:@"%@\t%@", pair[0], pair[1]];
            if (![seenPrimary containsObject:pairKey]) {
                [seenPrimary addObject:pairKey];
                [primary addObject:pair];
            }
        }
    }
    return primary;
}

id<MTLLibrary> load_or_compile_lib(
    id<MTLDevice> dev,
    void *img,
    NSString *folderPath,
    NSString *baseName,
    MTLCompileOptions *opts,
    NSMutableDictionary<NSString *, id<MTLLibrary>> *cache,
    NSMutableArray<NSString *> *ring
) {
    if (!baseName.length) return nil;
    id<MTLLibrary> cached = cache[baseName];
    if (cached) return cached;

    id<MTLLibrary> lib = nil;
    NSString *binName = [baseName stringByAppendingString:@".metallib"];
    NSData *binData = read_msl_entry(img, folderPath, binName);
    if (binData.length) {
        dispatch_data_t dd = dispatch_data_create(
            binData.bytes,
            binData.length,
            nil,
            DISPATCH_DATA_DESTRUCTOR_DEFAULT
        );
        lib = [dev newLibraryWithData:dd error:nil];
    }

    if (!lib) {
        NSString *srcName = [baseName stringByAppendingString:@".metal"];
        NSData *srcData = read_msl_entry(img, folderPath, srcName);
        if (srcData.length) {
            NSString *src = [[NSString alloc] initWithData:srcData encoding:NSUTF8StringEncoding];
            if (src.length) {
                NSError *compErr = nil;
                lib = [dev newLibraryWithSource:src options:opts error:&compErr];
                if (!lib && compErr) {
                    fprintf(stderr, "offline-pso: MSL compile failed for %s: %s\n",
                            srcName.UTF8String, compErr.localizedDescription.UTF8String);
                }
            }
        }
    }

    if (lib) {
        if (ring.count >= kPrebakeLibCacheSize) {
            NSString *evict = ring.firstObject;
            [ring removeObjectAtIndex:0];
            if (evict) [cache removeObjectForKey:evict];
        }
        cache[baseName] = lib;
        [ring addObject:baseName];
    }
    return lib;
}

bool read_depth_zero_from_game_dir(NSString *gameDir) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *gameTsvPath = [gameDir stringByAppendingPathComponent:@"dm/game.tsv"];
    if ([fm fileExistsAtPath:gameTsvPath]) {
        NSString *tsv = [NSString stringWithContentsOfFile:gameTsvPath
                                                  encoding:NSUTF8StringEncoding
                                                     error:nil];
        for (NSString *rawLine in [tsv componentsSeparatedByString:@"\n"]) {
            NSString *line = [rawLine stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (!line.length || [line hasPrefix:@"#"]) continue;
            NSArray<NSString *> *cols = [line componentsSeparatedByString:@"\t"];
            if (cols.count >= 2 && [cols[0] isEqualToString:@"depth_mode"]) {
                return [cols[1] isEqualToString:@"zero"];
            }
        }
    }
    NSString *profilePath = [gameDir stringByAppendingPathComponent:@"dm/profile.json"];
    NSData *pdata = [NSData dataWithContentsOfFile:profilePath];
    if (pdata.length) {
        id obj = [NSJSONSerialization JSONObjectWithData:pdata options:0 error:nil];
        if ([obj isKindOfClass:[NSDictionary class]]) {
            id dm = ((NSDictionary *)obj)[@"depth_mode"];
            if ([dm isKindOfClass:[NSString class]]) {
                return [(NSString *)dm isEqualToString:@"zero"];
            }
        }
    }
    return false;
}

void unlink_stale_offline_pso_archives(NSString *gameDir) {
    NSString *archiveDir = [gameDir stringByAppendingPathComponent:@"pso_archive"];
    NSString *finalPath = [archiveDir stringByAppendingPathComponent:@"pb0_offline.bin"];
    NSString *tmpPath = [finalPath stringByAppendingString:@".tmp"];
    NSString *mtl4aPath = [archiveDir stringByAppendingPathComponent:@"pb00000_offline.mtl4a"];
    (void)unlink(finalPath.fileSystemRepresentation);
    (void)unlink(tmpPath.fileSystemRepresentation);
    (void)unlink(mtl4aPath.fileSystemRepresentation);
}

void prebake_mtl4_pipelines(const char *game_dir_c, bool depth_zero, const volatile int *cancel_flag = nullptr) {
    @autoreleasepool {
        if (cancel_flag && *cancel_flag) return;
        emit_progress("Pre-baking Metal 4 PSO archive on GPU...", 0.75);

        NSString *gameDir = [NSString stringWithUTF8String:game_dir_c];
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            fprintf(stderr, "offline-pso: no Metal device available; skipping PSO pre-bake.\n");
            emit_progress("Shaders translated (no Metal device for pre-bake)", 1.0);
            return;
        }

        MTL4PipelineDataSetSerializerDescriptor *serDesc = [MTL4PipelineDataSetSerializerDescriptor new];
        serDesc.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
        id<MTL4PipelineDataSetSerializer> serializer = [dev newPipelineDataSetSerializerWithDescriptor:serDesc];
        if (!serializer) {
            fprintf(stderr, "offline-pso: Metal 4 serializer unavailable; skipping PSO pre-bake.\n");
            emit_progress("Shaders translated", 1.0);
            return;
        }

        MTL4CompilerDescriptor *compDesc = [MTL4CompilerDescriptor new];
        compDesc.pipelineDataSetSerializer = serializer;
        NSError *compErr = nil;
        id<MTL4Compiler> compiler = [dev newCompilerWithDescriptor:compDesc error:&compErr];
        if (!compiler) {
            fprintf(stderr, "offline-pso: Metal 4 compiler creation failed: %s\n",
                    compErr ? compErr.localizedDescription.UTF8String : "unknown");
            emit_progress("Shaders translated", 1.0);
            return;
        }

        NSString *mslBase = [gameDir stringByAppendingPathComponent:
                             [NSString stringWithFormat:@"msl/b-%s", DMSH_CHAIN]];
        NSString *imgPath = [mslBase stringByAppendingString:@".img"];
        NSString *pairsPath = [gameDir stringByAppendingPathComponent:@"dm/shader_pairs.tsv"];

        NSFileManager *fm = NSFileManager.defaultManager;
        BOOL isDir = NO;
        NSString *folderPath = ([fm fileExistsAtPath:mslBase isDirectory:&isDir] && isDir) ? mslBase : nil;
        void *img = nx18_offline_romfs_open(imgPath.fileSystemRepresentation);
        if (!img && !folderPath) {
            fprintf(stderr, "offline-pso: neither %s nor folder exists; skipping PSO pre-bake.\n",
                    imgPath.UTF8String);
            emit_progress("Shaders translated", 1.0);
            return;
        }

        NSString *pairsText = [NSString stringWithContentsOfFile:pairsPath
                                                        encoding:NSUTF8StringEncoding
                                                           error:nil];
        NSArray<NSArray<NSString *> *> *pairs = parse_shader_pairs(pairsText);
        if (pairs.count == 0) {
            if (img) nx18_offline_romfs_close(img);
            emit_progress("Shaders translated (no pairs to pre-bake)", 1.0);
            return;
        }
        if (cancel_flag && *cancel_flag) {
            if (img) nx18_offline_romfs_close(img);
            return;
        }
        unlink_stale_offline_pso_archives(gameDir);

        const NSUInteger totalPairs = MIN(pairs.count, kPrebakePairCap);
        if (pairs.count > kPrebakePairCap) {
            fprintf(stderr, "offline-pso: capping pre-bake to %lu of %lu pairs for memory safety.\n",
                    (unsigned long)totalPairs, (unsigned long)pairs.count);
        }

        // Apple's MTLLibraryOptimizationLevel only exposes Default (0, -O2) and Size (1); there is no -O1 enum,
        // and MTLCompileOptions cannot pass -fbracket-depth=1024 or -fwrapv (dmsh_ios_offline.py emits wrap ops).
        MTLCompileOptions *compileOpts = [MTLCompileOptions new];
        compileOpts.languageVersion = MTLLanguageVersion4_1;
        compileOpts.mathMode = MTLMathModeRelaxed;
        compileOpts.preserveInvariance = YES;
        compileOpts.optimizationLevel = MTLLibraryOptimizationLevelDefault;

        id<MTLLibrary> nopLib = [dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\nfragment void dm_nop_fs() {}\n"
                                                  options:compileOpts
                                                    error:nil];

        NSMutableDictionary<NSString *, NSDictionary *> *metaCache = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSString *, id<MTLLibrary>> *libCache = [NSMutableDictionary dictionaryWithCapacity:kPrebakeLibCacheSize];
        NSMutableArray<NSString *> *libRing = [NSMutableArray arrayWithCapacity:kPrebakeLibCacheSize];

        auto loadMeta = ^NSDictionary *(NSString *key) {
            if (!key.length) return nil;
            NSDictionary *cached = metaCache[key];
            if (cached) return cached;
            NSData *d = read_msl_entry(img, folderPath, [key stringByAppendingString:@"_b.json"]);
            if (!d.length) return nil;
            id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) {
                metaCache[key] = obj;
                return (NSDictionary *)obj;
            }
            return nil;
        };

        NSUInteger builtCount = 0;
        NSUInteger failedCount = 0;

        for (NSUInteger i = 0; i < totalPairs; i++) {
            if (cancel_flag && *cancel_flag) {
                fprintf(stderr, "offline-pso: pre-bake cancelled at %lu/%lu.\n",
                        (unsigned long)i, (unsigned long)totalPairs);
                if (img) nx18_offline_romfs_close(img);
                return;
            }
            @autoreleasepool {
                NSArray<NSString *> *pair = pairs[i];
                NSString *vk = pair[0];
                NSString *fk = pair.count > 1 ? pair[1] : @"";
                const bool depthOnly = (fk.length == 0);

                NSDictionary *vm = loadMeta(vk);
                NSDictionary *fmMeta = depthOnly ? nil : loadMeta(fk);
                if (!vm || (!depthOnly && !fmMeta)) continue;
                if (![vm[@"chain"] isEqual:@DMSH_CHAIN]) continue;
                if (!depthOnly && ![fmMeta[@"chain"] isEqual:@DMSH_CHAIN]) continue;
                if (vm[@"mesh_stage"] != nil) continue;
                if ([vm[@"layer_out"] boolValue]) continue;

                NSDictionary *pullDict = [vm[@"pull"] isKindOfClass:[NSDictionary class]] ? vm[@"pull"] : nil;
                const bool hasPull = (pullDict != nil);
                const bool hasVInputs = ([vm[@"vertex_inputs"] isKindOfClass:[NSArray class]] &&
                                         [(NSArray *)vm[@"vertex_inputs"] count] > 0);
                if (!hasPull && hasVInputs) continue;

                if (!depthOnly) {
                    NSDictionary *raster = [fmMeta[@"raster"] isKindOfClass:[NSDictionary class]] ? fmMeta[@"raster"] : nil;
                    if ([raster[@"primitive_id"] intValue] != 0) continue;
                }

                // [HOST-2] Match nvn_mtl.m pre_desc_ex_c: pick near=0 vertex entry (entry_z / main0_z) for depth_mode == zero.
                NSString *ventry = nil;
                if (hasPull) {
                    if (depth_zero && [pullDict[@"entry_z"] isKindOfClass:[NSString class]]) {
                        ventry = pullDict[@"entry_z"];
                    } else if (!depth_zero && [pullDict[@"entry"] isKindOfClass:[NSString class]]) {
                        ventry = pullDict[@"entry"];
                    } else {
                        ventry = depth_zero ? @"main0_z" : @"main0";
                    }
                } else {
                    if (depth_zero && [vm[@"entry_z"] isKindOfClass:[NSString class]]) {
                        ventry = vm[@"entry_z"];
                    } else if (!depth_zero && [vm[@"entry"] isKindOfClass:[NSString class]]) {
                        ventry = vm[@"entry"];
                    } else {
                        ventry = depth_zero ? @"main0_z" : @"main0";
                    }
                }

                NSString *fentry = @"main0";
                if (!depthOnly && [fmMeta[@"entry"] isKindOfClass:[NSString class]]) {
                    fentry = fmMeta[@"entry"];
                }

                NSString *vBase = [vk stringByAppendingString:(hasPull ? @"_bp" : @"_b")];
                id<MTLLibrary> vLib = load_or_compile_lib(dev, img, folderPath, vBase, compileOpts, libCache, libRing);
                if (!vLib) continue;

                id<MTLLibrary> fLib = nil;
                if (depthOnly) {
                    fLib = nopLib;
                    fentry = @"dm_nop_fs";
                } else {
                    NSString *fBase = [fk stringByAppendingString:@"_b"];
                    fLib = load_or_compile_lib(dev, img, folderPath, fBase, compileOpts, libCache, libRing);
                }
                if (!fLib) continue;

                MTL4LibraryFunctionDescriptor *vf = [MTL4LibraryFunctionDescriptor new];
                vf.library = vLib;
                vf.name = ventry;

                MTL4LibraryFunctionDescriptor *ff = [MTL4LibraryFunctionDescriptor new];
                ff.library = fLib;
                ff.name = fentry;

                MTL4RenderPipelineDescriptor *desc = [MTL4RenderPipelineDescriptor new];
                desc.vertexFunctionDescriptor = vf;
                desc.fragmentFunctionDescriptor = ff;
                desc.vertexDescriptor = [MTLVertexDescriptor vertexDescriptor];
                desc.rasterSampleCount = 1;
                for (NSUInteger c = 0; c < 8; c++) {
                    MTL4RenderPipelineColorAttachmentDescriptor *att = desc.colorAttachments[c];
                    att.pixelFormat = MTLPixelFormatUnspecialized;
                    att.writeMask = MTLColorWriteMaskUnspecialized;
                    att.blendingState = MTL4BlendStateUnspecialized;
                    att.sourceRGBBlendFactor = MTLBlendFactorUnspecialized;
                    att.destinationRGBBlendFactor = MTLBlendFactorUnspecialized;
                    att.sourceAlphaBlendFactor = MTLBlendFactorUnspecialized;
                    att.destinationAlphaBlendFactor = MTLBlendFactorUnspecialized;
                    att.rgbBlendOperation = MTLBlendOperationUnspecialized;
                    att.alphaBlendOperation = MTLBlendOperationUnspecialized;
                }

                NSError *psoErr = nil;
                id<MTLRenderPipelineState> pso = [compiler newRenderPipelineStateWithDescriptor:desc
                                                                            compilerTaskOptions:nil
                                                                                          error:&psoErr];
                if (pso) {
                    builtCount++;
                } else {
                    if (failedCount < 8) {
                        fprintf(stderr, "offline-pso: pair %s + %s failed: %s\n",
                                vk.UTF8String, fk.UTF8String,
                                psoErr ? psoErr.localizedDescription.UTF8String : "unknown");
                    }
                    failedCount++;
                }

                if ((i & 7u) == 0 || i + 1 == totalPairs) {
                    const double frac = 0.75 + 0.23 * (static_cast<double>(i + 1) / static_cast<double>(totalPairs));
                    char msg[128];
                    snprintf(msg, sizeof(msg), "Pre-baking Metal 4 PSOs (%lu/%lu)...",
                             (unsigned long)(i + 1), (unsigned long)totalPairs);
                    emit_progress(msg, frac);
                }
            }
        }

        if (img) nx18_offline_romfs_close(img);

        if (builtCount > 0) {
            NSString *archiveDir = [gameDir stringByAppendingPathComponent:@"pso_archive"];
            [fm createDirectoryAtPath:archiveDir
          withIntermediateDirectories:YES
                           attributes:nil
                                error:nil];
            NSString *finalPath = [archiveDir stringByAppendingPathComponent:@"pb0_offline.bin"];
            NSString *tmpPath = [finalPath stringByAppendingString:@".tmp"];
            (void)unlink(tmpPath.fileSystemRepresentation);

            // Pass error:nil matching nvn_mtl.m (avoids Apple Metal ARC crash on failed serialize).
            BOOL ok = [serializer serializeAsArchiveAndFlushToURL:[NSURL fileURLWithPath:tmpPath]
                                                            error:nil];
            if (ok && rename(tmpPath.fileSystemRepresentation, finalPath.fileSystemRepresentation) == 0) {
                // Zero-copy hardlink with .mtl4a name so nvn_mtl.m pso4_init auto-loads it on boot.
                NSString *mtl4aPath = [archiveDir stringByAppendingPathComponent:@"pb00000_offline.mtl4a"];
                (void)unlink(mtl4aPath.fileSystemRepresentation);
                (void)link(finalPath.fileSystemRepresentation, mtl4aPath.fileSystemRepresentation);
                fprintf(stderr, "offline-pso: pre-baked %lu Metal 4 PSOs (%lu failed) -> %s\n",
                        (unsigned long)builtCount, (unsigned long)failedCount, finalPath.UTF8String);
            } else {
                (void)unlink(tmpPath.fileSystemRepresentation);
                fprintf(stderr, "offline-pso: archive serialization failed (%lu built); continuing without pre-baked archive.\n",
                        (unsigned long)builtCount);
            }
        } else {
            fprintf(stderr, "offline-pso: 0 PSOs pre-baked (%lu failed); continuing.\n",
                    (unsigned long)failedCount);
        }

        emit_progress("Offline shaders & PSOs ready", 1.0);
    }
}

} // namespace

extern "C" int nx18_offline_shaders_available(void) {
    return 1;
}

extern "C" int nx18_compile_shaders_offline_ios(const char *shader_job_zip,
                                                const char *game_dir,
                                                const char *bundle_offline_res_dir,
                                                int prebake_mtl4,
                                                nx18_progress_cb progress_cb,
                                                void *progress_ctx,
                                                char *err_buf,
                                                size_t err_cap) {
    if (!shader_job_zip || !shader_job_zip[0] || !game_dir || !game_dir[0]) {
        write_err_msg(err_buf, err_cap, "Invalid arguments to nx18_compile_shaders_offline_ios.");
        return -1;
    }

    pthread_mutex_lock(&g_offline_mu);

    pthread_mutex_lock(&g_progress_mu);
    g_progress.cb = progress_cb;
    g_progress.ctx = progress_ctx;
    g_progress.scale = prebake_mtl4 ? 0.75 : 1.0;
    pthread_mutex_unlock(&g_progress_mu);

    auto clearProgress = []() {
        pthread_mutex_lock(&g_progress_mu);
        g_progress.cb = nullptr;
        g_progress.ctx = nullptr;
        g_progress.scale = 1.0;
        pthread_mutex_unlock(&g_progress_mu);
    };

    emit_progress("Starting offline shader translator...", 0.01);

    if (!ensure_python_initialized_locked(bundle_offline_res_dir, err_buf, err_cap)) {
        clearProgress();
        pthread_mutex_unlock(&g_offline_mu);
        return -1;
    }

    int rc = 0;
    long long ok_count = 0;
    long long failed_count = 0;
    long long total_count = 0;
    bool depth_zero = false;
    bool got_depth_mode = false;
    {
        PyGILState_STATE gstate = PyGILState_Ensure();
        PyObject *mod = PyImport_ImportModule("dmsh_ios_offline");
        if (!mod) {
            format_python_exception_locked(err_buf, err_cap);
            rc = -2;
        } else {
            PyObject *fn = PyObject_GetAttrString(mod, "build_from_job_zip");
            if (!fn || !PyCallable_Check(fn)) {
                Py_XDECREF(fn);
                if (PyErr_Occurred()) {
                    format_python_exception_locked(err_buf, err_cap);
                } else {
                    write_err_msg(err_buf, err_cap, "dmsh_ios_offline.build_from_job_zip is not callable.");
                }
                rc = -3;
            } else {
                PyObject *res = PyObject_CallFunction(fn, "sss", shader_job_zip, game_dir, DMSH_CHAIN);
                if (!res) {
                    format_python_exception_locked(err_buf, err_cap);
                    rc = -4;
                } else {
                    // [HOST-1] Inspect translation counts so 0-success batches never masquerade as ready.
                    if (PyDict_Check(res)) {
                        PyObject *ok_obj = PyDict_GetItemString(res, "ok");
                        PyObject *fail_obj = PyDict_GetItemString(res, "failed");
                        PyObject *tot_obj = PyDict_GetItemString(res, "total");
                        PyObject *dm_obj = PyDict_GetItemString(res, "depth_mode");
                        if (ok_obj && PyLong_Check(ok_obj)) ok_count = PyLong_AsLongLong(ok_obj);
                        if (fail_obj && PyLong_Check(fail_obj)) failed_count = PyLong_AsLongLong(fail_obj);
                        if (tot_obj && PyLong_Check(tot_obj)) total_count = PyLong_AsLongLong(tot_obj);
                        if (PyErr_Occurred()) PyErr_Clear();
                        if (dm_obj && PyUnicode_Check(dm_obj)) {
                            const char *dm_str = PyUnicode_AsUTF8(dm_obj);
                            if (dm_str) {
                                depth_zero = (strcmp(dm_str, "zero") == 0);
                                got_depth_mode = true;
                            }
                        }
                    }
                    Py_DECREF(res);
                }
                Py_DECREF(fn);
            }
            Py_DECREF(mod);
        }
        PyGILState_Release(gstate);
    }

    if (rc == 0 && total_count > 0 && ok_count == 0) {
        char msg[256];
        snprintf(msg, sizeof(msg),
                 "Offline shader translation produced 0/%lld shaders (%lld failed).",
                 total_count, failed_count);
        write_err_msg(err_buf, err_cap, msg);
        fprintf(stderr, "offline-shaders: %s\n", msg);
        rc = -5;
    } else if (rc == 0 && failed_count > 0) {
        fprintf(stderr, "offline-shaders: partial translation (%lld/%lld ok, %lld failed).\n",
                ok_count, total_count, failed_count);
    }

    if (rc == 0) {
        if (!got_depth_mode) {
            depth_zero = read_depth_zero_from_game_dir([NSString stringWithUTF8String:game_dir]);
        }
        if (prebake_mtl4) {
            prebake_mtl4_pipelines(game_dir, depth_zero);
        } else {
            unlink_stale_offline_pso_archives([NSString stringWithUTF8String:game_dir]);
            char ready_msg[128];
            if (failed_count > 0) {
                snprintf(ready_msg, sizeof(ready_msg),
                         "Offline shaders ready (%lld/%lld, %lld failed)",
                         ok_count, total_count, failed_count);
            } else {
                snprintf(ready_msg, sizeof(ready_msg), "Offline Metal 4.1 shaders ready");
            }
            emit_progress(ready_msg, 1.0);
        }
    }

    clearProgress();
    pthread_mutex_unlock(&g_offline_mu);
    return rc;
}

extern "C" int nx18_ios_run_canonical_prep(const char *spec_json_path,
                                           const char *bundle_offline_res_dir,
                                           nx18_progress_cb progress_cb,
                                           void *progress_ctx,
                                           char *err_buf,
                                           size_t err_cap) {
    if (!spec_json_path || !spec_json_path[0]) {
        write_err_msg(err_buf, err_cap, "Invalid spec_json_path for nx18_ios_run_canonical_prep.");
        return -1;
    }

    pthread_mutex_lock(&g_offline_mu);

    pthread_mutex_lock(&g_progress_mu);
    g_progress.cb = progress_cb;
    g_progress.ctx = progress_ctx;
    g_progress.scale = 1.0;
    pthread_mutex_unlock(&g_progress_mu);

    auto clearProgress = []() {
        pthread_mutex_lock(&g_progress_mu);
        g_progress.cb = nullptr;
        g_progress.ctx = nullptr;
        g_progress.scale = 1.0;
        pthread_mutex_unlock(&g_progress_mu);
    };

    emit_progress("Starting canonical NX18 pipeline...", 0.01);

    if (!ensure_python_initialized_locked(bundle_offline_res_dir, err_buf, err_cap)) {
        clearProgress();
        pthread_mutex_unlock(&g_offline_mu);
        return -1;
    }

    int rc = 0;
    {
        PyGILState_STATE gstate = PyGILState_Ensure();
        PyObject *mod = PyImport_ImportModule("ios_canonical_pipeline");
        if (!mod) {
            format_python_exception_locked(err_buf, err_cap);
            rc = -2;
        } else {
            PyObject *fn = PyObject_GetAttrString(mod, "run_from_spec");
            if (!fn || !PyCallable_Check(fn)) {
                Py_XDECREF(fn);
                if (PyErr_Occurred()) {
                    format_python_exception_locked(err_buf, err_cap);
                } else {
                    write_err_msg(err_buf, err_cap, "ios_canonical_pipeline.run_from_spec is not callable.");
                }
                rc = -3;
            } else {
                PyObject *res = PyObject_CallFunction(fn, "ss", spec_json_path, bundle_offline_res_dir ? bundle_offline_res_dir : "");
                if (!res) {
                    format_python_exception_locked(err_buf, err_cap);
                    rc = -4;
                } else {
                    Py_DECREF(res);
                }
                Py_DECREF(fn);
            }
            Py_DECREF(mod);
        }
        PyGILState_Release(gstate);
    }

    clearProgress();
    pthread_mutex_unlock(&g_offline_mu);
    return rc;
}

extern "C" int nx18_ios_refresh_launcher_json(const char *title_id,
                                              const char *game_dir,
                                              const char *dm_dir,
                                              const char *bundle_offline_res_dir,
                                              char *err_buf,
                                              size_t err_cap) {
    if (!title_id || !title_id[0] || !game_dir || !game_dir[0] || !dm_dir || !dm_dir[0]) {
        write_err_msg(err_buf, err_cap, "Invalid arguments for nx18_ios_refresh_launcher_json.");
        return -1;
    }

    pthread_mutex_lock(&g_offline_mu);

    if (!ensure_python_initialized_locked(bundle_offline_res_dir, err_buf, err_cap)) {
        pthread_mutex_unlock(&g_offline_mu);
        return -1;
    }

    int rc = 0;
    {
        PyGILState_STATE gstate = PyGILState_Ensure();
        PyObject *mod = PyImport_ImportModule("ios_canonical_pipeline");
        if (!mod) {
            format_python_exception_locked(err_buf, err_cap);
            rc = -2;
        } else {
            PyObject *fn = PyObject_GetAttrString(mod, "refresh_launcher_and_facts");
            if (!fn || !PyCallable_Check(fn)) {
                Py_XDECREF(fn);
                if (PyErr_Occurred()) {
                    format_python_exception_locked(err_buf, err_cap);
                } else {
                    write_err_msg(err_buf, err_cap, "ios_canonical_pipeline.refresh_launcher_and_facts is not callable.");
                }
                rc = -3;
            } else {
                PyObject *res = PyObject_CallFunction(
                    fn,
                    "ssss",
                    title_id,
                    game_dir,
                    dm_dir,
                    bundle_offline_res_dir ? bundle_offline_res_dir : ""
                );
                if (!res) {
                    format_python_exception_locked(err_buf, err_cap);
                    rc = -4;
                } else {
                    Py_DECREF(res);
                }
                Py_DECREF(fn);
            }
            Py_DECREF(mod);
        }
        PyGILState_Release(gstate);
    }

    pthread_mutex_unlock(&g_offline_mu);
    return rc;
}

extern "C" int nx18_ios_gpu_family_tag(char *out_buf, size_t cap) {
    if (!out_buf || cap < 8) return -1;
    out_buf[0] = '\0';
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev || !dev.name.length) return -1;
        NSString *lower = dev.name.lowercaseString;
        NSMutableString *slug = [NSMutableString stringWithCapacity:lower.length];
        BOOL lastDash = NO;
        for (NSUInteger i = 0; i < lower.length; i++) {
            unichar ch = [lower characterAtIndex:i];
            if ((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9')) {
                [slug appendFormat:@"%c", (char)ch];
                lastDash = NO;
            } else if (!lastDash && slug.length > 0) {
                [slug appendString:@"-"];
                lastDash = YES;
            }
        }
        while (slug.length > 0 && [slug characterAtIndex:slug.length - 1] == '-') {
            [slug deleteCharactersInRange:NSMakeRange(slug.length - 1, 1)];
        }
        if (!slug.length) return -1;
        snprintf(out_buf, cap, "%s", slug.UTF8String);
        return 0;
    }
}

extern "C" int nx18_ios_prebake_mtl4_for_game(const char *game_dir,
                                              const volatile int *cancel_flag,
                                              nx18_progress_cb progress_cb,
                                              void *progress_ctx) {
    if (!game_dir || !game_dir[0]) return -1;
    if (pthread_mutex_trylock(&g_offline_mu) != 0) return -2;
    {
        pthread_mutex_lock(&g_progress_mu);
        g_progress.cb = progress_cb;
        g_progress.ctx = progress_ctx;
        g_progress.scale = 1.0;
        pthread_mutex_unlock(&g_progress_mu);
    }
    NSString *gd = [NSString stringWithUTF8String:game_dir];
    BOOL depthZero = read_depth_zero_from_game_dir(gd);
    prebake_mtl4_pipelines(game_dir, depthZero, cancel_flag);
    {
        pthread_mutex_lock(&g_progress_mu);
        g_progress.cb = nullptr;
        g_progress.ctx = nullptr;
        pthread_mutex_unlock(&g_progress_mu);
    }
    pthread_mutex_unlock(&g_offline_mu);
    if (cancel_flag && *cancel_flag) return -3;
    NSString *archive = [gd stringByAppendingPathComponent:@"pso_archive/pb00000_offline.mtl4a"];
    return [NSFileManager.defaultManager fileExistsAtPath:archive] ? 0 : 1;
}

#else // !NX18_HAS_OFFLINE_SHADERS

extern "C" int nx18_offline_shaders_available(void) {
    return 0;
}

extern "C" int nx18_compile_shaders_offline_ios(const char *shader_job_zip,
                                                const char *game_dir,
                                                const char *bundle_offline_res_dir,
                                                int prebake_mtl4,
                                                nx18_progress_cb progress_cb,
                                                void *progress_ctx,
                                                char *err_buf,
                                                size_t err_cap) {
    (void)shader_job_zip;
    (void)game_dir;
    (void)bundle_offline_res_dir;
    (void)prebake_mtl4;
    (void)progress_cb;
    (void)progress_ctx;
    write_err_msg(
        err_buf,
        err_cap,
        "100% offline on-device shader libraries (libdmsh_xlate_ios.a, libspirv_cross_ios.a, libpython3.13.a) are not linked in this build of NX 18 Beam for iOS."
    );
    return -1;
}

extern "C" int nx18_ios_run_canonical_prep(const char *spec_json_path,
                                           const char *bundle_offline_res_dir,
                                           nx18_progress_cb progress_cb,
                                           void *progress_ctx,
                                           char *err_buf,
                                           size_t err_cap) {
    (void)spec_json_path;
    (void)bundle_offline_res_dir;
    (void)progress_cb;
    (void)progress_ctx;
    write_err_msg(
        err_buf,
        err_cap,
        "Canonical in-process NX18 Python pipeline is not linked in this build of NX 18 Beam for iOS."
    );
    return -1;
}

extern "C" int nx18_ios_refresh_launcher_json(const char *title_id,
                                              const char *game_dir,
                                              const char *dm_dir,
                                              const char *bundle_offline_res_dir,
                                              char *err_buf,
                                              size_t err_cap) {
    (void)title_id;
    (void)game_dir;
    (void)dm_dir;
    (void)bundle_offline_res_dir;
    write_err_msg(
        err_buf,
        err_cap,
        "Canonical in-process NX18 Python pipeline is not linked in this build of NX 18 Beam for iOS."
    );
    return -1;
}

extern "C" int nx18_ios_gpu_family_tag(char *out_buf, size_t cap) {
    if (out_buf && cap > 0) out_buf[0] = '\0';
    return -1;
}

extern "C" int nx18_ios_prebake_mtl4_for_game(const char *game_dir,
                                              const volatile int *cancel_flag,
                                              nx18_progress_cb progress_cb,
                                              void *progress_ctx) {
    (void)game_dir;
    (void)cancel_flag;
    (void)progress_cb;
    (void)progress_ctx;
    return -1;
}

#endif // NX18_HAS_OFFLINE_SHADERS
