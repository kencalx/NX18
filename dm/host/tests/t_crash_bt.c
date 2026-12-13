// crash.c's frame-pointer backtrace (dm_backtrace) names host return addresses by ra - 1: a return address points one instruction past its bl / blr, so after a noreturn
// call that ends a function (die, abort, diag_abort) it is +0 of whatever symbol follows in .text, and dladdr used to name that unrelated neighbour (upstream issue #3766:
// font_load_init.cold.1+0 and h_diag_SymName+0). The printed offset stays from the return address; guest module offsets and exact (pc) lookups are unchanged.
#include "../dm.h"
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void dm_backtrace_to(FILE *f, uint64_t fp);

// Adjacent global functions in .text: the return address of a noreturn bl at the end of t_bt_caller equals t_bt_next
__asm__(
    ".text\n.p2align 2\n"
    ".globl _t_bt_caller\n_t_bt_caller:\n"
    "    nop\n"
    "    nop\n"
    ".globl _t_bt_next\n_t_bt_next:\n"
    "    ret\n"
);
extern void t_bt_caller(void);
extern void t_bt_next(void);

static int checks, failed;
static void expect_str(const char *what, const char *want, const char *got) {
    checks++;
    if (strcmp(want, got)) { failed++; fprintf(stderr, "✗ %s:\n  want %s  got  %s", what, want, got); }
    else printf("✓ %s\n", what);
}

int main(void) {
    uint64_t caller = (uint64_t)(uintptr_t)t_bt_caller, next = (uint64_t)(uintptr_t)t_bt_next;
    checks++;
    if (next != caller + 8) { failed++; fprintf(stderr, "✗ adjacent test symbols separated: caller=%#llx next=%#llx\n", (unsigned long long)caller, (unsigned long long)next); }

    static uint8_t guest[0x2000];
    module_t mod; memset(&mod, 0, sizeof mod);
    snprintf(mod.name, sizeof mod.name, "main"); mod.base = guest; mod.size = sizeof guest;
    g_mod = &mod; g_nmod = 1;

    uint64_t frames[3][2];
    frames[2][0] = 0;            frames[2][1] = (uint64_t)(uintptr_t)guest + 0x1234;   // a guest return address keeps its exact offset
    frames[1][0] = (uint64_t)(uintptr_t)frames[2]; frames[1][1] = caller + 4;           // a mid-function return address: unchanged
    frames[0][0] = (uint64_t)(uintptr_t)frames[1]; frames[0][1] = next;                 // after a noreturn bl that ends t_bt_caller

    FILE *tf = tmpfile();
    if (!tf) { fputs("tmpfile failed\n", stderr); return 2; }
    dm_backtrace_to(tf, (uint64_t)(uintptr_t)frames[0]);
    char out[512] = {0}; rewind(tf); size_t n = fread(out, 1, sizeof out - 1, tf); out[n] = 0; fclose(tf);
    g_mod = NULL; g_nmod = 0;
    expect_str("backtrace names a noreturn call's frame by its caller", "[dm] bt: t_bt_caller+0x8 t_bt_caller+0x4 main+0x1234\n", out);

    // An exact lookup (a pc, not a return address) at t_bt_next still names t_bt_next
    Dl_info di = {0};
    checks++;
    if (!dladdr((void *)next, &di) || !di.dli_sname || strcmp(di.dli_sname, "t_bt_next")) { failed++; fprintf(stderr, "✗ exact lookup for t_bt_next: got %s\n", di.dli_sname ? di.dli_sname : "(null)"); }

    printf("t_crash_bt: %d checks, %d failed\n", checks, failed);
    return failed != 0;
}
