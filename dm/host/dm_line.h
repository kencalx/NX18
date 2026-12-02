// A static variable alone on a 128-byte cache line (docs/development.md, "Shared variables and 128-byte cache lines"). _Alignas(128) by itself only starts a variable on a
// line: the compiler packs the next variables into the rest of it, so a word one thread writes often still shared its line (g_done with the allocator's words, G with the spin
// settings, g_core_preempt with the main thread's yield counters and the handle table). DM_LINE(type, name[, initializer]) declares name##_line_, a union of the variable and 128
// bytes, aligned to 128: nothing else can land in its line. `used` keeps it a symbol of its own (clang's global merging would fold it into _MergedGlobals, which nm cannot see
// into). The file then names the variable through it, so the code reads as before:
//     DM_LINE(_Atomic uint64_t, g_done);
//     #define g_done (g_done_line_.g_done)
// DM_LINE_ARR(type, name, [n]) is the same for an array. dm/host/tests/line128.py (make -C dm/host/tests line128) checks a built binary with nm -n: every name##_line_ starts a
// line and the next symbol is 128 bytes on or more.
#pragma once
#define DM_LINE_ARR(T, name, dim, ...) \
    static union { T name dim; char name##_line_pad_[128]; } name##_line_ __attribute__((aligned(128), used)) __VA_OPT__(= { .name = __VA_ARGS__ })
#define DM_LINE(T, name, ...) DM_LINE_ARR(T, name, , __VA_ARGS__)
