"""Worker configuration and cancellation of the rewriter's actual fork pool, without game files."""
import ast
import importlib.util
import json
import os
from pathlib import Path
import pickle
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
import unittest

REPO = Path(__file__).resolve().parents[3]
TOOLS = REPO / 'dm/tools'
SOURCE = TOOLS / 'patch_nso.py'
HAS_CAPSTONE = importlib.util.find_spec('capstone') is not None


def alive(pid):
    try: os.kill(pid, 0); return True
    except ProcessLookupError: return False


def wait_until(test):
    until = time.monotonic() + 5
    while time.monotonic() < until:
        if test(): return True
        time.sleep(0.01)
    return False


def pool_helper():
    """patch_nso is a command-line program: its real pool helper and process signal handler, extracted as the spin tests extract its analysis."""
    tree = ast.parse(SOURCE.read_text())
    body: list[ast.stmt] = [n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == 'in_parallel'
            or isinstance(n, ast.Expr) and isinstance(n.value, ast.Call) and isinstance(n.value.func, ast.Attribute)
            and isinstance(n.value.func.value, ast.Name) and n.value.func.value.id == 'signal' and n.value.func.attr == 'signal']
    return 'import multiprocessing, os, signal, sys, time\nfrom pathlib import Path\nWORKERS = 2\n' + ast.unparse(ast.Module(body=body, type_ignores=[])) + '\n'


class RewriteWorkers(unittest.TestCase):
    def test_invalid_worker_count_stops_before_loading_the_module(self):
        for value in ('0', '-1', 'many'):
            with self.subTest(value=value):
                r = subprocess.run([sys.executable, str(SOURCE), 'not-a-module', 'unused', 'main'],
                                   env=dict(os.environ, DM_REWRITE_J=value), capture_output=True, text=True)
                self.assertNotEqual(r.returncode, 0)
                self.assertIn('[RED] DM_REWRITE_J must be a positive integer', r.stderr)
                self.assertNotIn('Traceback', r.stderr)

    def test_sigterm_reaps_the_active_pool(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            script = root / 'pool.py'
            script.write_text(pool_helper()
                              + f'def task(n):\n    Path({tmp!r}, str(os.getpid())).touch()\n    while True: time.sleep(1)\n'
                              + '\nin_parallel(task, [(0,), (1,)])\n')
            p = subprocess.Popen([sys.executable, str(script)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
            pids = []
            try:
                self.assertTrue(wait_until(lambda: len(list(root.glob('[0-9]*'))) == 2), 'pool did not start both jobs')
                pids = [int(f.name) for f in root.glob('[0-9]*')]
                p.terminate(); p.communicate(timeout=5)
                self.assertTrue(wait_until(lambda: all(not alive(pid) for pid in pids)), 'workers still alive after the rewriter stopped')
            finally:
                try: os.killpg(p.pid, signal.SIGKILL)
                except ProcessLookupError: pass
                p.communicate(timeout=5)

    def test_workers_cannot_lose_the_pool_sigterm(self):
        # Pool.terminate's one SIGTERM must end a worker wherever it lands. A worker with the rewriter's Python handler could lose it while starting and hang the rewrite in about 1 of 6,000
        # small pools under load, too rare and too slow to catch by repeating them. So check what rules it out: blocked from the fork on, then the default action, unblocked, before any job.
        script = pool_helper() + '''
import json, os, signal, sys
TERM = signal.SIGTERM
at_fork = {'blocked': None}
os.register_at_fork(after_in_child=lambda: at_fork.update(blocked=TERM in signal.pthread_sigmask(signal.SIG_BLOCK, [])))
def job(n):
    return at_fork['blocked'], signal.getsignal(TERM) == signal.SIG_DFL, TERM in signal.pthread_sigmask(signal.SIG_BLOCK, [])
results = in_parallel(job, [(0,), (1,)])
print(json.dumps({'workers': results, 'parent_blocked': TERM in signal.pthread_sigmask(signal.SIG_BLOCK, []), 'parent_handler': callable(signal.getsignal(TERM))}))
'''
        r = subprocess.run([sys.executable, '-c', script], capture_output=True, text=True, timeout=30)
        self.assertEqual(r.returncode, 0, r.stderr)
        got = json.loads(r.stdout)
        self.assertEqual(got['workers'], [[True, True, False]] * 2)
        self.assertEqual((got['parent_blocked'], got['parent_handler']), (False, True))

    def test_sigterm_during_teardown_waits_for_it_to_finish(self):
        # raised inside Pool.terminate, the handler's sys.exit would stop it halfway: it must act once the pool is gone
        script = pool_helper() + '''
import multiprocessing.pool, os, signal
real = multiprocessing.pool.Pool.terminate
def signal_then_terminate(self):
    os.kill(os.getpid(), signal.SIGTERM)
    real(self)
    print('terminated', *(w.pid for w in self._pool), flush=True)
multiprocessing.pool.Pool.terminate = signal_then_terminate
def job(n): return n
in_parallel(job, [(0,), (1,)])
print('carried on', flush=True)
'''
        r = subprocess.run([sys.executable, '-c', script], capture_output=True, text=True, timeout=30)
        self.assertEqual(r.returncode, 143, r.stderr)
        self.assertIn('terminated', r.stdout)
        self.assertNotIn('carried on', r.stdout)

    def test_sigterm_during_pool_start_reaps_the_workers(self):
        # a SIGTERM that arrives while the mask is on takes effect once the pool exists, and still goes through its context manager
        script = pool_helper() + '''
import os, signal, sys, time
real = multiprocessing.context.BaseContext.Pool
def pool_then_signal(self, *args, **kwargs):
    pool = real(self, *args, **kwargs)
    print(*(w.pid for w in pool._pool), flush=True)
    os.kill(os.getpid(), signal.SIGTERM)
    return pool
multiprocessing.context.BaseContext.Pool = pool_then_signal
def job(n): time.sleep(60)
in_parallel(job, [(0,), (1,)])
'''
        p = subprocess.Popen([sys.executable, '-c', script], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
        try:
            out, _ = p.communicate(timeout=20)
            self.assertEqual(p.returncode, 143)
            pids = [int(pid) for pid in out.split()]
            self.assertEqual(len(pids), 2)
            self.assertTrue(wait_until(lambda: all(not alive(pid) for pid in pids)), 'workers still alive after the rewriter stopped')
        finally:
            try: os.killpg(p.pid, signal.SIGKILL)
            except ProcessLookupError: pass
            p.communicate(timeout=5)


def _sub_w_imm(rd, rn, imm12):
    return 0x51000000 | ((imm12 & 0xFFF) << 10) | (rn << 5) | rd


def _cbnz_w(rt, frm, to):
    d = (to - frm) // 4
    return 0x35000000 | ((d & 0x7FFFF) << 5) | rt


def _build_large_synthetic_nso(fns, build_id_hex):
    """Build an uncompressed NSO0 with room for >= 64 functions in .text + .eh_frame."""
    text_sz = 0x4000
    ro_sz = 0x4000
    data_sz = 0x1000
    raw = bytearray(text_sz + ro_sz + data_sz)
    struct.pack_into('<I', raw, 4, 0x20)
    raw[0x20:0x24] = b'MOD0'
    eh_hdr = text_sz
    cie = text_sz + 0x1000
    struct.pack_into('<ii', raw, 0x30, eh_hdr - 0x20, eh_hdr + 0xC + len(fns) * 8 - 0x20)
    raw[eh_hdr:eh_hdr + 4] = bytes((1, 0x1B, 3, 0x3B))
    struct.pack_into('<iI', raw, eh_hdr + 4, cie - (eh_hdr + 4), len(fns))
    struct.pack_into('<II', raw, cie, 16, 0)
    raw[cie + 8:cie + 17] = b'\x01zR\0\x04\x78\x1e\x01\x1b'
    for i, (start, words) in enumerate(sorted(fns.items())):
        struct.pack_into('<' + 'I' * len(words), raw, start, *words)
        fde = cie + 0x40 + i * 24
        struct.pack_into('<ii', raw, eh_hdr + 0xC + i * 8, start - eh_hdr, fde - eh_hdr)
        struct.pack_into('<IIiI', raw, fde, 16, fde + 4 - cie, start - (fde + 8), len(words) * 4)
    hdr = bytearray(0x100)
    hdr[0:4] = b'NSO0'
    struct.pack_into('<III', hdr, 0x10, 0x100, 0x0, text_sz)
    struct.pack_into('<III', hdr, 0x20, 0x100 + text_sz, text_sz, ro_sz)
    struct.pack_into('<IIII', hdr, 0x30, 0x100 + text_sz + ro_sz, text_sz + ro_sz, data_sz, 0)
    hdr[0x40:0x50] = bytes.fromhex(build_id_hex)
    struct.pack_into('<III', hdr, 0x60, text_sz, ro_sz, data_sz)
    return bytes(hdr) + bytes(raw)


@unittest.skipUnless(HAS_CAPSTONE, 'capstone not installed')
class ParallelX18AutoRename(unittest.TestCase):
    def test_ipc_plan_picklable_and_build_parity(self):
        if str(TOOLS) not in sys.path:
            sys.path.insert(0, str(TOOLS))
        import x18_rename as xr
        from nso_asm import ADDI, BL, LDP_POST, MOVX, STP_PRE

        ret = 0xD65F03C0
        blr_x8 = 0xD63F0100
        # Whole-function plan containing both bl (direct call) and blr x8 (indirect callr)
        fn = [
            STP_PRE(29, 30, 31, -16),
            0x910003FD,
            ADDI(18, 18, 1),
            ADDI(18, 18, 2),
            BL(0x100 + 4 * 4, 0x200),
            ADDI(18, 18, 3),
            blr_x8,
            _sub_w_imm(0, 0, 1),
            _cbnz_w(0, 0x100 + 4 * 8, 0x108),
            MOVX(0, 18),
            LDP_POST(29, 30, 31, 16),
            ret,
        ]
        img = bytearray(0x2000)
        struct.pack_into(f'<{len(fn)}I', img, 0x100, *fn)
        struct.pack_into('<I', img, 0x200, ret)
        p = xr.plan(img, 0x100, 0x100 + 4 * len(fn), fn_starts=frozenset({0x100, 0x200}), allow_tpidr=True)
        self.assertIn('ins', p)
        self.assertEqual(set(p['call_reads']), {4, 6})
        self.assertIn(8, p['call_reads'][6])

        ipc_p = xr.ipc_plan(p)
        self.assertNotIn('ins', ipc_p)
        roundtrip_p = pickle.loads(pickle.dumps(ipc_p))
        self.assertEqual(
            xr.build(roundtrip_p, 0x1000, 0x4000, 508, 0x8000, ktls_index=509, ktlr_index=510),
            xr.build(p, 0x1000, 0x4000, 508, 0x8000, ktls_index=509, ktlr_index=510),
        )

        # Loop-region plan
        fn_loop = [
            STP_PRE(29, 30, 31, -16),
            0x910003FD,
            ADDI(18, 18, 1),
            ADDI(18, 18, 2),
            ADDI(18, 18, 3),
            ADDI(18, 18, 4),
            _sub_w_imm(0, 0, 1),
            _cbnz_w(0, 0x300 + 4 * 7, 0x308),
            LDP_POST(29, 30, 31, 16),
            ret,
        ]
        struct.pack_into(f'<{len(fn_loop)}I', img, 0x300, *fn_loop)
        loops = xr.plan_loops(img, 0x300, 0x300 + 4 * len(fn_loop), allow_tpidr=True, min_sites=3)
        self.assertEqual(len(loops), 1)
        ipc_lp = xr.ipc_plan(loops[0])
        self.assertNotIn('ins', ipc_lp)
        roundtrip_lp = pickle.loads(pickle.dumps(ipc_lp))
        self.assertEqual(
            xr.build_loop(roundtrip_lp, 0x1400, 0x4000, 508, 0x8000, ktls_index=509, ktlr_index=510),
            xr.build_loop(loops[0], 0x1400, 0x4000, 508, 0x8000, ktls_index=509, ktlr_index=510),
        )

    def test_parallel_x18_auto_rename_fork_pool_parity(self):
        if str(TOOLS) not in sys.path:
            sys.path.insert(0, str(TOOLS))
        from nso_asm import ADDI, BL, LDP_POST, MOVX, STP_PRE

        ret = 0xD65F03C0
        callee = 0x100
        fns = {callee: [ret]}
        addr = 0x180
        # 34 whole-fn candidates (>= 8 loop sites, half calling callee) -> triggers in_parallel(_x18_auto_plan_one)
        for idx in range(34):
            body = [STP_PRE(29, 30, 31, -16), 0x910003FD]
            for k in range(8):
                body.append(ADDI(18, 18, (k % 5) + 1))
            if idx % 2 == 0:
                body.append(BL(addr + 4 * len(body), callee))
            body.append(_sub_w_imm(0, 0, 1))
            body.append(_cbnz_w(0, addr + 4 * len(body), addr + 8))
            body += [MOVX(0, 18), LDP_POST(29, 30, 31, 16), ret]
            fns[addr] = body
            addr += 0x60
        # 34 loop-region candidates (4 loop sites: < 8 whole-fn min, >= 3 loop min) -> triggers in_parallel(_x18_auto_loop_one)
        for _ in range(34):
            body = [STP_PRE(29, 30, 31, -16), 0x910003FD]
            for k in range(4):
                body.append(ADDI(18, 18, k + 1))
            body.append(_sub_w_imm(0, 0, 1))
            body.append(_cbnz_w(0, addr + 4 * len(body), addr + 8))
            body += [LDP_POST(29, 30, 31, 16), ret]
            fns[addr] = body
            addr += 0x40
        self.assertLess(addr, 0x4000)

        nso_bytes = _build_large_synthetic_nso(fns, '44994499449944994499449944994499')
        with tempfile.TemporaryDirectory() as tmp:
            tpath = Path(tmp)
            tools = tpath / 'dm' / 'tools'
            prof = tpath / 'dm' / 'games' / 'TESTPARX18'
            tools.mkdir(parents=True)
            prof.mkdir(parents=True)
            for f in TOOLS.iterdir():
                if f.is_file():
                    shutil.copy2(f, tools / f.name)
            (prof / 'game.tsv').write_text('', encoding='utf-8')
            (prof / 'patches.py').write_text('BINDING = []\n', encoding='utf-8')
            src = tpath / 'sdk.nso'
            src.write_bytes(nso_bytes)

            outs = {}
            for workers in ('1', '2'):
                out = tpath / f'out_{workers}'
                out.mkdir()
                env = {k: v for k, v in os.environ.items() if k != 'DM_X18_AUTO'}
                env.update({'DM_GAME': 'TESTPARX18', 'DM_GAMES_DIR': '', 'DM_REWRITE_J': workers})
                r = subprocess.run(
                    [sys.executable, '-B', str(tools / 'patch_nso.py'), str(src), str(out), 'sdk'],
                    env=env, capture_output=True, text=True, timeout=60,
                )
                self.assertEqual(r.returncode, 0, f'DM_REWRITE_J={workers} failed:\n{r.stderr}')
                self.assertNotIn('[RED]', r.stdout)
                self.assertIn('34 whole functions (306 sites), 34 loop regions (136 sites)', r.stdout)
                outs[workers] = {
                    name: (out / name).read_bytes()
                    for name in ('sdk.patched.bin', 'sdk.fixups.tsv', 'sdk.changed.tsv')
                }
            self.assertEqual(outs['2'], outs['1'])


if __name__ == '__main__': unittest.main()
