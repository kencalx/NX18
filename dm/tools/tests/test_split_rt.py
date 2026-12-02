"""BNSH fixtures the split tests share (upstream NXNative's test_split_rt.py), and NX 18's rule for NVN2's ray-tracing stage: with no ray-tracing translation (shader_binary.RT
is False; upstream's dmsh_rt.py is not ported), a stage-8 descriptor at program +0x38 is left out and the other stages read as before. Entirely synthetic."""
from pathlib import Path
import struct
import sys
import unittest

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/tools/fuzz'))
sys.path.insert(0, str(REPO))
import fuzz_shader_split as fz
import shader_binary

ss = fz.ss


def record(*args, **kwargs) -> tuple[dict, dict]:   # upstream builds a ray-tracing module here (test_dmsh_rt_build); a test that needs one is skipped on NX 18
    raise unittest.SkipTest('NX 18 has no ray-tracing translation (shader_binary.RT)')


def bnsh(variations):
    """Each variation lists (program-pointer offset, control, unchanged code)."""
    programs = 0x100 + len(variations) * 0x40
    descriptors = programs + len(variations) * 0x50
    data = bytearray(descriptors + sum(map(len, variations)) * 0x20)
    data[:8] = b'BNSH\0\0\0\0'
    data[0x60:0x64] = b'grsc'
    struct.pack_into('<IQ', data, 0x7c, len(variations), 0x100)
    marks = []
    descriptor = descriptors
    for i, variation in enumerate(variations):
        program = programs + i * 0x50
        struct.pack_into('<Q', data, 0x110 + i * 0x40, program)
        for slot, control, code in variation:
            struct.pack_into('<Q', data, program + slot, descriptor)
            pctl = len(data)
            pcode = pctl + len(control)
            data.extend(control + code)
            struct.pack_into('<QQII', data, descriptor + 8, pctl, pcode, len(code), len(control))
            marks.append(dict(program=program, descriptor=descriptor, control=pctl, code=pcode))
            descriptor += 0x20
    struct.pack_into('<I', data, 0x1c, len(data))
    return bytes(data), marks


def nvn2_stage(stage):
    control = bytearray(0xe0)
    struct.pack_into('<II', control, 0, 0x98761234, 0xc9)
    struct.pack_into('<I', control, 0x44, 32)
    control[0x56] = stage
    return bytes(control), bytes(32)


class RayTracingLeftOut(unittest.TestCase):
    def test_a_stage8_descriptor_is_left_out_and_the_other_stages_stay(self):
        self.assertFalse(shader_binary.RT)
        rt, rt_code = nvn2_stage(8)
        task, task_code = nvn2_stage(6)
        mesh, mesh_code = nvn2_stage(7)
        data, _ = bnsh([[(8, *fz.VS), (0x28, *fz.PS), (0x38, rt, rt_code), (0x40, task, task_code), (0x48, mesh, mesh_code)]])
        self.assertEqual([row[1] for row in ss.bnsh_shaders(data, 0, 'mixed')], ['vs', 'ps', 'ts', 'ms'])

    def test_legacy_following_words_do_not_create_an_rt_descriptor(self):
        data, marks = bnsh([[(8, *fz.VS), (0x28, *fz.PS)]])
        self.assertEqual([row[1] for row in ss.bnsh_shaders(data, 0, 'old')], ['vs', 'ps'])


if __name__ == '__main__':
    unittest.main()
