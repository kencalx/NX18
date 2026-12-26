"""dmsh_chain.code_form, the text dmsh_build.py's CODE_FP hashes: edits that cannot change what the build computes leave it alone, every other edit changes it. And the helpers of
dmsh_build.py that CODE_FP and the chain version have to cover."""
import ast
from pathlib import Path
import sys
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parents[3]
TOOLS = REPO / 'dm/gfx/tools'
sys.path.insert(0, str(TOOLS))
import dmsh_chain  # noqa: E402

BASE = '''"""module doc"""
import re
LIMIT = 8   # a limit
def f(x, y=1):
    """what f does"""
    s = "text"
    return x + y if x else len(s)
class C:
    """a class"""
    def m(self): return LIMIT
'''


def form(src, blank=()): return dmsh_chain.code_form(src, blank)


class CodeForm(unittest.TestCase):
    def test_edits_that_cannot_change_output_keep_the_form(self):
        for what, src in (
                ('comment', BASE.replace('# a limit', '# another limit, longer').replace('s = "text"', '# note\n    s = "text"')),
                ('docstring', BASE.replace('what f does', 'rewritten').replace('module doc', 'x').replace('"""a class"""', '"""b"""')),
                ('docstring removed', BASE.replace('    """what f does"""\n', '')),
                ('blank lines and layout', BASE.replace('def f(x, y=1):', '\n\ndef f( x,y = 1 ):').replace('LIMIT = 8', 'LIMIT=8').replace("'", '"'))):
            with self.subTest(what):
                self.assertEqual(form(src), form(BASE))

    def test_edits_that_can_change_output_change_the_form(self):
        for what, src in (
                ('operator', BASE.replace('x + y', 'x - y')),
                ('constant', BASE.replace('LIMIT = 8', 'LIMIT = 9')),
                ('float constant', BASE.replace('LIMIT = 8', 'LIMIT = 8.0')),
                ('string literal', BASE.replace('"text"', '"texts"')),
                ('default argument', BASE.replace('y=1', 'y=2')),
                ('statement', BASE.replace('    s = "text"\n', '    s = "text"\n    s += "!"\n')),
                ('name', BASE.replace('def m(self)', 'def n(self)')),
                ('bare string statement that is not a docstring', BASE.replace('    s = "text"\n', '    s = "text"\n    "not a docstring"\n')),
                ('decorator', BASE.replace('def f(', '@staticmethod\ndef f('))):
            with self.subTest(what):
                self.assertNotEqual(form(src), form(BASE))

    def test_blanked_function_bodies(self):
        self.assertEqual(form(BASE.replace('x + y', 'x * y'), {'f'}), form(BASE, {'f'}))
        self.assertNotEqual(form(BASE.replace('x + y', 'x * y'), {'m'}), form(BASE, {'m'}))
        self.assertNotEqual(form(BASE.replace('def f(x, y=1)', 'def f(x, y=2)'), {'f'}), form(BASE, {'f'}))   # the signature stays

    def test_python_version_is_part_of_the_form(self):
        with mock.patch.object(sys, 'version_info', (3, 99, 0)):
            other = form(BASE)
        self.assertNotEqual(other, form(BASE))

    def test_real_build_script(self):
        src = (TOOLS / 'dmsh_build.py').read_text()
        self.assertEqual(form(src + '\n# trailing comment\n'), form(src))
        self.assertNotEqual(form(src + '\nX = 1\n'), form(src))
        self.assertNotEqual(form(src.replace("'--msl-pad-fragment-output'", "'--msl-pad-fragment-output', '--msl-decoration-binding'")), form(src))


NO_OUTPUT = {'dmsh_mtlcache', 'dmsh_pch'}   # they only make a compile cheaper, and never change an output


class Coverage(unittest.TestCase):
    """A helper of dmsh_build.py that decides what a shader's library holds has to change the chain version, and, if it runs only when a shader misses the cache, that shader's key:
    a hit restores the old output and skips it."""
    def setUp(self):
        tree = ast.parse((TOOLS / 'dmsh_build.py').read_text())
        names = {a.asname or a.name: a.name for n in ast.walk(tree) if isinstance(n, ast.Import) for a in n.names}
        self.imported = {m for m in names.values() if m.startswith('dmsh_')}
        self.code_fp = next(n for n in ast.walk(tree) if isinstance(n, ast.Assign) and getattr(n.targets[0], 'id', '') == 'CODE_FP')
        whole = next(n for n in ast.walk(self.code_fp) if isinstance(n, ast.comprehension)).iter   # the modules it hashes whole
        self.keyed = {names[n.id] for n in ast.walk(whole) if isinstance(n, ast.Name) and names.get(n.id, '').startswith('dmsh_')}

    def test_in_the_chain_version(self):
        chain = {Path(f).name for f in dmsh_chain.FILES}
        self.assertEqual({m for m in self.imported if m + '.py' not in chain} - NO_OUTPUT, set())

    def test_in_the_shader_key(self):
        # made again from the restored MSL on every build, a hit too: dmsh_fetch (but for screen_varyings), dmsh_vin, dmsh_pull, dmsh_mesh (and dmsh_side's dmsh_alpha, dmsh_logic, which
        # only its unit calls), and dmsh_pcomp: pc_finish composes each pair's kernel from the two shaders' restored MSL on every build, as mesh_finish does a mesh library (and the
        # module is in the chain version, test_in_the_chain_version). dmsh_side is keyed: fs_uint and fs_dual write main0's shared body. dmsh_facts: its row is in the key
        self.assertEqual(self.imported - self.keyed - NO_OUTPUT - {'dmsh_fetch', 'dmsh_vin', 'dmsh_pull', 'dmsh_mesh', 'dmsh_pcomp', 'dmsh_facts'}, set())

    def test_pass_compute_kernels_made_on_every_build(self):   # what keeps dmsh_pcomp out of the key: pc_finish runs for every pair of every build, from output(), not inside the cache-miss path
        tree = ast.parse((TOOLS / 'dmsh_build.py').read_text())
        users = {f.name for f in ast.walk(tree) if isinstance(f, ast.FunctionDef)
                 for n in ast.walk(f) if isinstance(n, ast.Attribute) and isinstance(n.value, ast.Name) and n.value.id == 'dmsh_pcomp'}
        self.assertEqual(users, {'pc_finish'})
        pc = next(f for f in tree.body if isinstance(f, ast.FunctionDef) and f.name == 'pc_finish')   # a top-level function
        calls = {n.func.id for n in ast.walk(pc) if isinstance(n, ast.Call) and isinstance(n.func, ast.Name)}
        self.assertIn('output', calls)   # the restored (or just built) MSL of both shaders
        src = (TOOLS / 'dmsh_build.py').read_text()
        self.assertIn('ex.submit(pc_finish, p) for p in _pc', src)
        self.assertIn('_pc = sorted(dmsh_chain.pc_pairs(GAME))', src)

    def test_screen_varyings_in_the_shader_key(self):   # raster_facts takes it when a shader misses the cache, and a hit restores what it gave from the reflection
        names = {n.attr for n in ast.walk(self.code_fp) if isinstance(n, ast.Attribute)}
        for f in ('screen_varyings', 'screen_positions', '_entry_screen', '_lin'): self.assertIn(f, names)


class ScopedFingerprints(unittest.TestCase):
    """CODE_FP hashes only base-translation definitions of dmsh_build.py, while SIDE_FP hashes side-library helpers."""
    def _load_helpers(self):
        src = (TOOLS / 'dmsh_build.py').read_text()
        tree = ast.parse(src)
        want_assigns = {'TRANSLATION_DEFS', 'SIDE_DEFS', 'RULES'}
        want_funcs = {'translation_code_form', 'side_code_form'}
        nodes: list[ast.stmt] = [
            n for n in tree.body
            if (isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id in want_assigns for t in n.targets))
            or (isinstance(n, ast.FunctionDef) and n.name in want_funcs)
        ]
        ns = {'ast': ast, 'dmsh_chain': dmsh_chain, '__file__': str(TOOLS / 'dmsh_build.py')}
        exec(compile(ast.Module(body=nodes, type_ignores=[]), str(TOOLS / 'dmsh_build.py'), 'exec'), ns)
        return src, tree, ns

    def test_orchestration_edits_keep_translation_code_form(self):
        src, _, ns = self._load_helpers()
        base = ns['translation_code_form'](src)
        for label, needle, repl in (
            ('progress', "'step': step", "'step': step, 'extra_debug': 1"),
            ('commit', 'for p in staged: os.unlink(p)', 'for p in staged: os.unlink(p)\n        _ = 1'),
            ('publish_library', 'check_reset()', 'check_reset()\n    _ = 2'),
            ('summary', "print(f'shaders {len(res)}:", "print(f'total shaders {len(res)}:"),
        ):
            with self.subTest(label):
                self.assertIn(needle, src)
                self.assertEqual(ns['translation_code_form'](src.replace(needle, repl, 1)), base)

    def test_translation_edits_change_translation_code_form(self):
        src, _, ns = self._load_helpers()
        base = ns['translation_code_form'](src)
        for label, needle, repl in (
            ('METAL_DEPTH', "'-fbracket-depth=1024'", "'-fbracket-depth=2048'"),
            ('SG_OPS', "333: 'true'", "333: 'pred'"),
            ('vs_pad', 'float4(0.0, 0.0, 0.0, 1.0)', 'float4(0.0, 0.0, 0.0, 0.0)'),
            ('job_for', "extra['arch'] = 'sm86'", "extra['arch'] = 'sm89'"),
            ('finish', "j['stage'] == 'ps'", "j['stage'] == 'fs'"),
        ):
            with self.subTest(label):
                self.assertIn(needle, src)
                self.assertNotEqual(ns['translation_code_form'](src.replace(needle, repl, 1)), base)

    def test_side_library_edits_change_side_code_form_not_translation_code_form(self):
        src, _, ns = self._load_helpers()
        base_t = ns['translation_code_form'](src)
        base_s = ns['side_code_form'](src)
        needle = "PULL_STATS['generated'] += 1"
        repl = "PULL_STATS['generated'] += 2"
        self.assertIn(needle, src)
        edited = src.replace(needle, repl, 1)
        self.assertEqual(ns['translation_code_form'](edited), base_t)
        self.assertNotEqual(ns['side_code_form'](edited), base_s)

    def test_translation_defs_cover_base_translation_callees(self):
        _, tree, ns = self._load_helpers()
        top_funcs = {n.name: n for n in tree.body if isinstance(n, ast.FunctionDef)}
        excluded = {'stage_dir', 'output', 'output_of', 'clone', 'atomic_json', 'rec_of', 'write_refl',
                    'vs_libraries', 'ps_libraries', 'pull_finish', 'vin_finish'}
        tdefs = ns['TRANSLATION_DEFS']
        for root in ('finish', 'geometry_finish', 'job_for'):
            self.assertIn(root, tdefs)
            for node in ast.walk(top_funcs[root]):
                if isinstance(node, ast.Call) and isinstance(node.func, ast.Name):
                    callee = node.func.id
                    if callee in top_funcs and callee not in excluded:
                        self.assertIn(callee, tdefs, f'{root}() calls {callee}() which must be in TRANSLATION_DEFS')


if __name__ == '__main__':
    unittest.main()
