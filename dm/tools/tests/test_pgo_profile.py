"""The PGO profile's staleness check (dm/tools/pgo.py check; docs/development.md, PGO). The live check compiles the Mac host's objects front end only to get each function's
control-flow hash as the build sees it, and weighs the committed profile's functions by their counts: it fails the pass only when the profile cannot apply at all (unreadable by
this toolchain, or under pgo.FAIL_APPLIED of its counts still matching), and only warns (printed, the pass goes on) when more than pgo.WARN_STALE of the counts went stale.
The rest are unit tests of the IR reading and the verdict, without a compiler."""
import shutil, sys, unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/tools'))
import pgo


def rec(name, h, counts):
    return (name, str(h), ['# Func Hash:', str(h), '# Num Counters:', str(len(counts)), '# Counter Values:', *map(str, counts)])


class ReadIR(unittest.TestCase):
    IR = '''@__profn_dm_log = weak hidden constant [6 x i8] c"dm_log"
@"__profn_nvn_mtl.m__[DmPartFB error]" = private constant [27 x i8] c"nvn_mtl.m:-[DmPartFB error]"
@"__profn_nvn_mtl.m_pool_walk" = private constant [19 x i8] c"nvn_mtl.m:pool_walk", align 1
@__profn_q = private constant [5 x i8] c"a\\22b:q"
define void @f() {
  call void @llvm.instrprof.increment(ptr @__profn_dm_log, i64 0, i32 1, i32 0)
  call void @llvm.instrprof.increment(ptr @"__profn_nvn_mtl.m__[DmPartFB error]", i64 742261418966908927, i32 1, i32 0)
  call void @llvm.instrprof.increment(ptr @"__profn_nvn_mtl.m_pool_walk", i64 -1, i32 4, i32 0)
  call void @llvm.instrprof.increment.step(ptr @"__profn_nvn_mtl.m_pool_walk", i64 -1, i32 4, i32 2, i64 3)
  call void @llvm.instrprof.increment(ptr @__profn_q, i64 5, i32 1, i32 0)
}
declare void @llvm.instrprof.increment(ptr, i64, i32, i32)'''

    def test_names_and_hashes(self):
        self.assertEqual(pgo.ir_functions(self.IR), {('dm_log', '0'), ('nvn_mtl.m:-[DmPartFB error]', '742261418966908927'),
                                                     ('nvn_mtl.m:pool_walk', str(2 ** 64 - 1)), ('a"b:q', '5')})


class Verdict(unittest.TestCase):
    CUR = {('a', '1'): 'x.c', ('x.c:b', '2'): 'x.c', ('c', '3'): 'y.c'}

    def test_weight(self):
        self.assertEqual(pgo.weight(rec('a', 1, [5, 0, 7])[2]), 12)
        self.assertEqual(pgo.weight(['# Func Hash:', '1']), 0)

    def test_fresh(self):
        a = pgo.assess([rec('a', 1, [100]), rec('x.c:b', 2, [50])], self.CUR)
        self.assertEqual(a['verdict'], 'ok'); self.assertEqual(a['applied'], 1.0); self.assertEqual(a['covered'], 2)

    def test_mild_drift_warns_only_over_the_threshold(self):
        small = pgo.assess([rec('a', 1, [97]), rec('c', 9, [3])], self.CUR)   # 3% of the counts in a changed function
        self.assertEqual(small['verdict'], 'ok'); self.assertEqual([n for _, n in small['changed']], ['c'])
        big = pgo.assess([rec('a', 1, [90]), rec('c', 9, [6]), rec('gone', 4, [4])], self.CUR)   # 6% changed, 4% gone
        self.assertEqual(big['verdict'], 'warn'); self.assertAlmostEqual(big['stale'], 0.10); self.assertEqual([n for _, n in big['gone']], ['gone'])

    def test_profile_that_no_longer_applies_fails(self):
        a = pgo.assess([rec('a', 9, [90]), rec('x.c:b', 2, [10])], self.CUR)   # the hot function changed: 10% still applies
        self.assertEqual(a['verdict'], 'fail')
        self.assertEqual(pgo.assess([], self.CUR)['verdict'], 'fail')


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'needs Xcode (clang, llvm-profdata)')
class CommittedProfile(unittest.TestCase):
    def test_profile_applies(self):
        verdict, text = pgo.check()
        print('\n' + text, file=sys.stderr)   # the verdict and its numbers in the pass's output, a warning included
        self.assertNotEqual(verdict, 'fail', text)

    def test_provenance_names_this_profile(self):
        p = pgo.provenance()
        self.assertIsNotNone(p, 'dm/pgo/host.provenance.json is missing or not JSON (scripts/pgo_retrain.py writes it)')
        assert p is not None
        for k in ('profile_sha256', 'trained', 'source_commit', 'game', 'procedure'): self.assertIn(k, p)
        if p['profile_sha256'] != pgo.sha256(pgo.PROFILE):
            print('\nPGO: dm/pgo/host.provenance.json describes another profile than dm/pgo/host.profdata (record the training with scripts/pgo_retrain.py)', file=sys.stderr)


if __name__ == '__main__':
    unittest.main()
