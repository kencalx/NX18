"""Production reflection conversion with synthetic translator descriptors."""
from pathlib import Path
import sys
import unittest

TOOLS = Path(__file__).resolve().parents[1] / 'tools'
sys.path.insert(0, str(TOOLS))
import dmsh_abi
import dmsh_reflect


REFLECT = dmsh_reflect.reflect


def bindings(stage, offsets, flags, cb_slot=0):
    source = 'struct spvDescriptorSetBuffer0\n{\n' + ''.join(
        f'    device uint* gp_s{i} [[id({i})]];\n' for i in range(len(offsets))) + '};\n'
    res = {'sbufs': [{'binding': 40 + i, 'slot': i, 'cb_slot': cb_slot,
                      'cb_offset': off // 4, 'flags': flag}
                     for i, (off, flag) in enumerate(zip(offsets, flags))]}
    return REFLECT('synthetic', stage, source, res)


class StorageBuffers(unittest.TestCase):
    def test_geometry_driver_table_offsets(self):
        got = bindings('gs', [0x410, 0x430], [1, 1])
        self.assertEqual([(b['kind'], b['reg']) for b in got], [('sbuf', 0), ('sbuf', 2)])

    def test_write_flag_from_translator_json(self):
        # BufferUsageFlags.Write = 1 << 0; Program.cs serializes it unchanged.
        got = bindings('cs', [0x310, 0x320], [1, 0])
        self.assertEqual([b['rw'] for b in got], [True, False])

    def test_write_flag_for_address_in_guest_uniform(self):
        got = bindings('gs', [0x38], [1], cb_slot=3)
        self.assertEqual((got[0]['kind'], got[0]['reg'], got[0]['off'], got[0]['rw']),
                         ('sbuf_ubo', 0, 0x38, True))

    def test_existing_stage_tables(self):
        for stage, base in [('vs', 0x110), ('cs', 0x310), ('ps', 0x510)]:
            with self.subTest(stage=stage):
                got = bindings(stage, [base, base + 15 * 16], [0, 0])
                self.assertEqual([b['reg'] for b in got], [0, 15])

    def test_unknown_or_unaligned_offsets_stay_unresolved(self):
        self.assertIsNone(bindings('gs', [0x414], [1])[0]['reg'])
        self.assertIsNone(bindings('hs', [0x410], [1])[0]['reg'])


class BufferImageOffsets(unittest.TestCase):
    # The translator gives each buffer image an index in the offset table (Program.cs "tbx", TranslationFlags.MetalBufferImageBias), and the reflection
    # gives it to the image's binding, found by the slot and the handle its name carries; the table itself is bank DMSH_TBIAS_BANK
    def test_offset_table_and_image_indices(self):
        source = ('struct spvDescriptorSetBuffer0\n{\n'
                  f'    constant _17* cp_c{dmsh_abi.TBIAS_BANK} [[id(0)]];\n'
                  '    texture_buffer<uint, access::read_write> cp_i_tcb_48_r32ui [[id(1)]];\n'
                  '    texture2d<uint, access::write> cp_i_tcb_4A_r32ui [[id(2)]];\n'
                  '    texture_buffer<uint, access::write> cp_i_cb3_A_r32ui [[id(3)]];\n'
                  '    texture_buffer<uint, access::write> cp_i_tcb_4C_r32ui [[id(4)]];\n'
                  '};\n')
        res = {'sbufs': [], 'images': [
            {'binding': 1, 'cbuf_slot': -1, 'handle': 0x48, 'tbx': 0},
            {'binding': 2, 'cbuf_slot': -1, 'handle': 0x4A},
            {'binding': 3, 'cbuf_slot': 3, 'handle': 0xA, 'tbx': 1},
            {'binding': 4, 'cbuf_slot': -1, 'handle': 0x4C}]}   # past the table: no index
        got = REFLECT('synthetic', 'cs', source, res)
        self.assertEqual([(b['kind'], b.get('tbx')) for b in got],
                         [(dmsh_abi.KIND_TBIAS, None), (dmsh_abi.KIND_IMG, 0), (dmsh_abi.KIND_IMG, None), (dmsh_abi.KIND_IMG_UBO, 1), (dmsh_abi.KIND_IMG, None)])
        self.assertEqual([b.get('reg') for b in got[1:]], [0, 1, 0, 2])

    def test_slot_must_match(self):   # the same handle word in another constant buffer is another image
        res = {'images': [{'binding': 1, 'cbuf_slot': 3, 'handle': 0x48, 'tbx': 0}]}
        self.assertIsNone(dmsh_reflect.buffer_image_bias('cp_i_tcb_48_r32ui', res))
        self.assertEqual(dmsh_reflect.buffer_image_bias('cp_i_cb3_48_r32ui', res), 0)

    def test_buffer_texture_keeps_both_words_of_a_separate_handle(self):
        source = ('struct spvDescriptorSetBuffer0\n{\n'
                  '    texture_buffer<float> vp_t_cb1114127_10030000 [[id(0)]];\n'
                  '    texture_buffer<float> vp_t_cb15_0 [[id(1)]];\n'
                  '};\n')
        got = REFLECT('synthetic', 'vs', source, {'sbufs': []})
        self.assertEqual((got[0]['kind'], got[0]['reg'], got[0]['off'], got[0]['sreg'], got[0]['soff']),
                         ('tbuf_ubo', 12, 0, 13, 48))
        self.assertEqual((got[1]['kind'], got[1]['reg'], got[1]['off']), ('tbuf_ubo', 12, 0))
        self.assertNotIn('soff', got[1])

    def test_buffer_texture_indices(self):
        # A buffer texture read through a texture slot (c2 word 8: slot 0) or through a handle in a uniform buffer gets its index from the translator's textures, never from an
        # image with the same handle
        source = ('struct spvDescriptorSetBuffer0\n{\n'
                  f'    constant _17* cp_c{dmsh_abi.TBIAS_BANK} [[id(0)]];\n'
                  '    texture_buffer<float> cp_t_tcb_8 [[id(1)]];\n'
                  '    texture_buffer<uint> cp_t_cb3_A [[id(2)]];\n'
                  '    texture2d<float> cp_t_tcb_A [[id(3)]];\n'
                  '};\n')
        res = {'sbufs': [], 'images': [{'binding': 9, 'cbuf_slot': -1, 'handle': 0x8, 'tbx': 3}], 'textures': [
            {'binding': 1, 'cbuf_slot': -1, 'handle': 0x8, 'tbx': 0},
            {'binding': 2, 'cbuf_slot': 3, 'handle': 0xA, 'tbx': 1},
            {'binding': 3, 'cbuf_slot': -1, 'handle': 0xA}]}
        got = REFLECT('synthetic', 'cs', source, res)
        self.assertEqual([(b['kind'], b.get('tbx')) for b in got],
                         [(dmsh_abi.KIND_TBIAS, None), (dmsh_abi.KIND_TBUF, 0), (dmsh_abi.KIND_TBUF_UBO, 1), (dmsh_abi.KIND_TEX, None)])
        self.assertIsNone(dmsh_reflect.buffer_image_bias('cp_t_cb4_A', res))   # another uniform slot
        self.assertEqual(got[0]['n'], 4)   # the table's length: entries 0 to 3 in one uint4 (the image's entry 3 counts)

    def test_buffer_texture_arrays(self):
        # An array of buffer textures (a dynamic slot array, cb0_40000000; an array of the driver table's handles, cb2) takes an entry per element from its first; an array of
        # other textures with the same handle takes none, and the table is as long as the entries, in uint4s
        source = ('struct spvDescriptorSetBuffer0\n{\n'
                  f'    constant _17* vp_c{dmsh_abi.TBIAS_BANK} [[id(0)]];\n'
                  '    array<texture_buffer<float>, 32> vp_tb_cb0_40000000 [[id(1)]];\n'
                  '    array<texture2d<float>, 32> vp_t2d_cb0_40000000 [[id(33)]];\n'
                  '    array<texture_buffer<uint>, 301> vp_tb_cb2_0 [[id(65)]];\n'
                  '};\n')
        res = {'sbufs': [], 'images': [], 'textures': [
            {'binding': 1, 'cbuf_slot': 0, 'handle': 0x40000000, 'array': 32, 'tbx': 0},
            {'binding': 2, 'cbuf_slot': 0, 'handle': 0x40000000, 'array': 32},
            {'binding': 3, 'cbuf_slot': 2, 'handle': 0, 'array': 301, 'tbx': 32}]}
        got = {b['msl_name']: b for b in REFLECT('synthetic', 'vs', source, res)}
        self.assertEqual(got[f'vp_c{dmsh_abi.TBIAS_BANK}']['n'], 336)   # 32 + 301 entries, to whole uint4s
        self.assertEqual(got['vp_tb_cb0_40000000'].get('tbx'), 0)
        self.assertIsNone(got['vp_t2d_cb0_40000000'].get('tbx'))
        self.assertEqual((got['vp_tb_cb2_0']['kind'], got['vp_tb_cb2_0'].get('tbx')), (dmsh_abi.KIND_TEX_C2A, 32))


class PoolTable(unittest.TestCase):
    # Global memory traced to no storage buffer (Donkey Kong Bananza's gsys vertex shader c9a56f796ea4a4cd): the translator reserves the host's pool table as a storage buffer
    # under the sentinel cb slot; it is not a game buffer, and it writes when one of the notes is a store or an atomic
    def reflect(self, notes):
        source = 'struct spvDescriptorSetBuffer0\n{\n    device uint* vp_s0 [[id(0)]];\n    device uint* vp_s1 [[id(1)]];\n};\n'
        res = {'sbufs': [{'binding': 40, 'slot': 0, 'cb_slot': 0, 'cb_offset': 0x110 // 4, 'flags': 0},
                         {'binding': 41, 'slot': 1, 'cb_slot': dmsh_abi.GMEM_MAP_CB_SLOT, 'cb_offset': 0, 'flags': 0}],
               'notes': notes}
        return REFLECT('synthetic', 'vs', source, res)

    def test_stores_make_it_writable(self):
        got = self.reflect(['Global memory operation "Store" traced to no storage buffer: it goes through the memory pool table.'])
        self.assertEqual([(b['kind'], b.get('reg'), b['rw']) for b in got], [('sbuf', 0, False), ('gmem_map', None, True)])

    def test_atomics_make_it_writable(self):
        got = self.reflect(['Global memory operation "AtomicAdd" traced to no storage buffer: it goes through the memory pool table.'])
        self.assertTrue(got[1]['rw'])

    def test_loads_only_read(self):
        got = self.reflect(['Global memory operation "Load" traced to no storage buffer: it goes through the memory pool table.'])
        self.assertEqual((got[1]['kind'], got[1]['rw']), ('gmem_map', False))

    def test_pointer_sources_use_the_existing_table(self):
        got = self.reflect(['translator: gptr site 1: c0[68] +0', 'translator: gptr site 0: c0[68] +8', 'translator: gptr site 2: c3[14] +16'])
        self.assertEqual([b['kind'] for b in got], ['sbuf', 'gmem_map'])
        self.assertEqual(got[1]['pointers'], [[0, 8], [0, 0]])
        self.assertFalse(got[1]['rw'])

    def test_pointer_sources_follow_each_stage_table(self):
        for stage, base in dmsh_reflect.SSBO.items():
            with self.subTest(stage=stage):
                got = dmsh_reflect.gptr_sites(stage, {'notes': [f'translator: gptr site 0: c0[{(base + dmsh_abi.C0_ROW) // 4}] +32']})
                self.assertEqual(got, [[1, 32]])
        with self.assertRaises(ValueError):
            dmsh_reflect.gptr_sites('vs', {'notes': ['translator: gptr site 1: c0[68] +0']})

    def test_write_log(self):   # the stores also log their pages in a host buffer reserved at offset 1 of the sentinel slot
        source = 'struct spvDescriptorSetBuffer0\n{\n    device uint* vp_s0 [[id(0)]];\n    device uint* vp_s1 [[id(1)]];\n};\n'
        res = {'sbufs': [{'binding': 40, 'slot': 0, 'cb_slot': dmsh_abi.GMEM_MAP_CB_SLOT, 'cb_offset': 0, 'flags': 0},
                         {'binding': 41, 'slot': 1, 'cb_slot': dmsh_abi.GMEM_MAP_CB_SLOT, 'cb_offset': dmsh_abi.GMEM_LOG_CB_OFFSET, 'flags': 1}],
               'notes': ['Global memory operation "Store" traced to no storage buffer: it goes through the memory pool table.']}
        got = REFLECT('synthetic', 'vs', source, res)
        self.assertEqual([(b['kind'], b['rw']) for b in got], [('gmem_map', True), ('gmem_log', True)])


class DriverTableBindings(unittest.TestCase):
    def reflect(self, members):
        source = 'struct spvDescriptorSetBuffer0\n{\n' + ''.join(f'    {t} {n} [[id({i})]];\n' for t, n, i in members) + '};\n'
        return REFLECT('synthetic', 'ps', source, {'sbufs': []})

    def test_combined_handles(self):   # Luigi's Mansion 3's shadow cascades: element k = the handle at c2 byte 8k
        got = self.reflect([('array<texture2d_array<float>, 301>', 'fp_t2das_cb2_0', 0), ('array<sampler, 301>', 'fp_t2das_cb2_0Smplr', 301)])
        self.assertEqual([(b['kind'], b['off'], b.get('soff')) for b in got], [('tex_c2a', 0, None), ('samp_c2a', 0, None)])

    def test_one_separate_sampler_word(self):   # EA SPORTS FC 27's lights: texture words from c2 byte 0, the sampler word at c2 byte 0x570 ORed into each
        got = self.reflect([('array<texture2d<float>, 301>', 'fp_t2d_cb196610_10570000', 0), ('array<sampler, 301>', 'fp_t2d_cb196610_10570000Smplr', 301)])
        self.assertEqual([(b['kind'], b['off'], b.get('soff')) for b in got], [('tex_c2a', 0, 0x570), ('samp_c2a', 0, 0x570)])

    def test_sampler_word_in_another_buffer_is_not_a_driver_table_array(self):   # the sampler word in c3 (slots 0x40002): not this form
        got = self.reflect([('array<texture2d<float>, 301>', 'fp_t2d_cb262146_10570000', 0)])
        self.assertNotEqual(got[0]['kind'], 'tex_c2a')

    def test_direct_handle_in_sampler_table(self):
        tex, samp, twin = self.reflect([
            ('texture2d<float>', 'fp_t_tcb_15C', 0),
            ('sampler', 'fp_t_tcb_15CSmplr', 1),
            ('sampler', 'fp_t_tcb_15CSmplr_w', 2),
        ])
        self.assertEqual((tex['kind'], tex['off']), ('tex_c2a', 0x570))
        self.assertEqual((samp['kind'], samp['reg']), ('samp', 1))
        self.assertEqual((twin['kind'], twin['reg'], twin['border_bit']), ('samp', 1, 0))

    def test_direct_handle_outside_sampler_table_stays_unresolved(self):
        tex, samp = self.reflect([('texture2d<float>', 'fp_t_tcb_25A', 0), ('sampler', 'fp_t_tcb_25ASmplr', 1)])
        self.assertEqual((tex['kind'], tex['reg']), ('tex', None))
        self.assertEqual((samp['kind'], samp['reg']), ('samp_tex', None))


class UniformArraysWithDriverSampler(unittest.TestCase):
    def test_sampler_word_in_c2(self):   # Kirby Air Riders' shadows: texture handles in c[6], the separate sampler word at c2 byte 0x570
        source = 'struct spvDescriptorSetBuffer0\n{\n    array<depth2d<float>, 32> fp_t2ds_cb196614_10570000 [[id(0)]];\n    array<sampler, 32> fp_t2ds_cb196614_10570000Smplr [[id(32)]];\n};\n'
        tex, samp = REFLECT('synthetic', 'ps', source, {'sbufs': []})
        self.assertEqual((tex['kind'], tex['reg'], tex['off'], tex.get('soff')), ('tex_ubo', 3, 0, None))
        self.assertEqual((samp['kind'], samp['reg'], samp['off'], samp['soff'], samp['sreg']), ('samp_ubo', 3, 0, 0x570, dmsh_abi.SREG_C2))


def builder_unfillable():
    return lambda src, stage='ps': dmsh_reflect.unfillable(dmsh_reflect.drv_reads(src), stage)


UNFILLABLE = builder_unfillable()


class DriverReads(unittest.TestCase):
    def test_computed_c2_index_reads_the_filled_tables(self):   # EA SPORTS FC 27's lights: (*spvDescriptorSet0.fp_c2)._m0[int(_237)][_239]
        self.assertEqual(UNFILLABLE('float _241 = (*spvDescriptorSet0.fp_c2)._m0[int(_237)][_239];'), [])

    def test_computed_c0_index_is_refused(self):
        self.assertEqual(UNFILLABLE('float x = (*spvDescriptorSet0.fp_c0)._m0[int(_5)].x;'), ['c0 dynamic index'])

    def test_c2_word_outside_the_tables_is_refused(self):
        self.assertEqual(UNFILLABLE('float x = (*spvDescriptorSet0.fp_c2)._m0[0].x;'), ['c2+0x0'])

    # Metroid Prime Remastered's sample position lookup (04023899305e93e1): the 0x630 row's masks and shifts, then a byte of the table at 0x620 by a computed index
    SAMPLE_LOOKUP = ('int _79 = int(_70) & as_type<int>((*spvDescriptorSet0.fp_c0)._m0[99].w);\n'
                     'float _107 = (*spvDescriptorSet0.fp_c0)._m0[int(_103)][_105];')

    def test_sample_position_lookup_is_filled_in_a_pixel_shader(self):
        self.assertEqual(UNFILLABLE(self.SAMPLE_LOOKUP), [])

    def test_sample_rows_are_not_filled_for_other_stages(self):
        self.assertEqual(UNFILLABLE(self.SAMPLE_LOOKUP, 'vs'), ['c0 dynamic index', 'c0+0x630'])

    # PRAGMATA's sample position lookup without the grid (a689530d00090ebf): a byte of the table at 0x620 + the sample index, row 98
    SAMPLE_BYTE = ('float _115 = as_type<float>(gl_SampleID);\n'
                   'int _141 = as_type<int>(_115) + 1568;\n'
                   'uint _144 = uint(int(uint(_141) >> uint(2)));\n'
                   'uint _146 = uint(int(uint(int(_144)) >> uint(2)));\n'
                   'int _148 = int(_144) & 3;\n'
                   'float _150 = (*spvDescriptorSet0.fp_c0)._m0[int(_146)][_148];')

    def test_sample_byte_by_the_sample_index_is_filled_in_a_pixel_shader(self):
        self.assertEqual(UNFILLABLE(self.SAMPLE_BYTE), [])

    def test_sample_byte_is_not_filled_for_other_stages(self):
        self.assertEqual(UNFILLABLE(self.SAMPLE_BYTE, 'vs'), ['c0+0x620'])

    def test_index_reassigned_in_a_loop_stays_dynamic(self):
        self.assertEqual(UNFILLABLE(self.SAMPLE_BYTE.replace('int _148', '_146 = 7u;\nint _148')), ['c0 dynamic index'])


class RasterFactsWave5(unittest.TestCase):
    def test_vs_depth_fma_skipped_for_direct_attr(self):
        src = '''struct main0_in { float4 m_0 [[attribute(0)]]; };
struct main0_out { float4 gl_Position [[position]]; };
vertex main0_out main0(main0_in in [[stage_in]])
{
    main0_out out = {};
    float _1 = in.m_0.x;
    float _2 = in.m_0.y;
    float _3 = in.m_0.z;
    out.gl_Position.x = _1;
    out.gl_Position.y = _2;
    out.gl_Position.z = _3;
    out.gl_Position.w = 1.0;
    out.gl_Position.z = fma(out.gl_Position.z, 0.5, out.gl_Position.w * 0.5);
    return out;
}'''
        r = dmsh_reflect.raster_facts('vs', src)
        self.assertEqual(r['pos_attr'], 0)
        self.assertEqual(r['pos_w'], 'one')

    def test_affine_2d_and_ubo_z(self):
        src = '''struct main0_in { float4 m_22 [[attribute(2)]]; };
struct main0_out { float4 gl_Position [[position]]; };
vertex main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])
{
    main0_out out = {};
    float _41 = in.m_22.x;
    float _43 = in.m_22.y;
    out.gl_Position.x = _41 * 2.0;
    out.gl_Position.y = _43 * 2.0;
    out.gl_Position.z = (*spvDescriptorSet0.vp_c4)._m0[3].x;
    out.gl_Position.w = 1.0;
    out.gl_Position.z = fma(out.gl_Position.z, 0.5, out.gl_Position.w * 0.5);
    return out;
}'''
        r = dmsh_reflect.raster_facts('vs', src)
        self.assertEqual(r['pos_attr'], 2)
        self.assertEqual(r['pos_z'], 'ubo')
        self.assertEqual(r['pos_z_ubo'], [1, 3, 0])
        self.assertEqual(r['pos_scale'], [2.0, 2.0, 1.0])

    def test_vertex_id_fullscreen_triangle(self):
        src = '''struct main0_out { float4 gl_Position [[position]]; };
vertex main0_out main0(uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    float _41 = as_type<float>(int(gl_VertexIndex));
    float _43 = float(as_type<int>(_41) & 2);
    float _45 = float((as_type<int>(_41) << 1) & 2);
    float _47 = fma(_43, 2.0, -1.0);
    float _102 = fma(_45, -2.0, 1.0);
    out.gl_Position.x = _47;
    out.gl_Position.y = _102;
    out.gl_Position.z = 1.0;
    out.gl_Position.w = 1.0;
    out.gl_Position.z = fma(out.gl_Position.z, 0.5, out.gl_Position.w * 0.5);
    return out;
}'''
        r = dmsh_reflect.raster_facts('vs', src)
        self.assertEqual(r['pos_attr'], -1)
        self.assertEqual(r['pos_vid'][:3], [[-1.0, 1.0, 1.0, 1.0], [-1.0, -3.0, 1.0, 1.0], [3.0, 1.0, 1.0, 1.0]])

    def test_gptr_ubo_bank_and_fixed(self):
        got = dmsh_reflect.gptr_sites('cs', {'notes': ['translator: gptr site 0: c4[ubo] +dyn', 'translator: gptr site 1: c5[ubo] +16']})
        self.assertEqual(got, [[0x81, 0xffff], [0x82, 16]])

    def test_gptr_compute_c0_ubo_table(self):
        # Compute UBO slot 13 is at c0 + DMSH_C0_CS_UBO (0x210) + 13 * 0x10 = 0x2e0 (word 184)
        got = dmsh_reflect.gptr_sites('cs', {'notes': ['translator: gptr site 0: c0[184] +48', 'translator: gptr site 1: c0[184] +32']})
        self.assertEqual(got, [[0x8d, 48], [0x8d, 32]])
        # Non-compute stages do not use the compute c0 UBO table
        self.assertEqual(dmsh_reflect.gptr_sites('vs', {'notes': ['translator: gptr site 0: c0[184] +48']}), [])


class Wrapped1DBufferPool(unittest.TestCase):
    # Wrapped-1D buffer texture reads through a bindless 2D texture pool (FF7 Rebirth MassiveEnvironment):
    # pool_arrays() wraps the 2D pool in spvPoolRows_<nm> and routes .read(coord, lod) through dm_pool_read2d(),
    # while reflect() flags the tex_pool binding with fetch1d=True so the host encodes the 5-word header.
    SRC_READ = '''#include <metal_stdlib>
using namespace metal;
struct spvDescriptorSetBuffer0
{
    array<texture2d<float>, 1048576> cp_t2d_cb0_40000000 [[id(0)]];
    array<texture2d<float>, 1048576> cp_t2d_other_cb0_40000000 [[id(1048576)]];
};
kernel void main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], uint tid [[thread_position_in_grid]])
{
    constexpr sampler s(filter::nearest);
    uint h = tid & 1048575u;
    float4 a = spvDescriptorSet0.cp_t2d_cb0_40000000[h].read(uint2(int2(int(tid) & 16383, int(tid) >> 14)), 0);
    float4 b = spvDescriptorSet0.cp_t2d_cb0_40000000[h].sample(s, float2(0.5));
    float4 c = spvDescriptorSet0.cp_t2d_other_cb0_40000000[h].sample(s, float2(0.5));
    (void)(a + b + c);
}
'''

    def test_pool_arrays_rewrites_read_to_spvPoolRows_and_dm_pool_read2d(self):
        out = dmsh_reflect.pool_arrays(self.SRC_READ)
        self.assertIn('struct spvPoolRows_cp_t2d_cb0_40000000', out)
        self.assertIn('constant spvPoolRows_cp_t2d_cb0_40000000* cp_t2d_cb0_40000000 [[id(0)]];', out)
        self.assertIn('dm_pool_read2d(spvDescriptorSet0.cp_t2d_cb0_40000000,', out)
        # Non-.read() access on the same pool uses (&...->rows->e[0])[...] and shares the deduped mark
        self.assertIn('(&spvDescriptorSet0.cp_t2d_cb0_40000000->rows->e[0])[', out)
        self.assertIn('.sample(s, float2(0.5))', out)
        self.assertIn('uint dm_pm_0 = 0xffffffffu;', out)
        # Pool without .read() stays a plain spvPool_ (no fetch1d overhead)
        self.assertNotIn('struct spvPoolRows_cp_t2d_other_cb0_40000000', out)
        self.assertIn('constant spvPool_cp_t2d_other_cb0_40000000* cp_t2d_other_cb0_40000000', out)

    def test_reflect_marks_fetch1d_only_on_spvPoolRows_bindings(self):
        out = dmsh_reflect.pool_arrays(self.SRC_READ)
        got = {b['msl_name']: b for b in REFLECT('synthetic', 'cs', out, {'sbufs': []})}
        self.assertEqual(got['cp_t2d_cb0_40000000']['kind'], dmsh_abi.KIND_TEX_POOL)
        self.assertTrue(got['cp_t2d_cb0_40000000'].get('fetch1d'))
        self.assertEqual(got['cp_t2d_other_cb0_40000000']['kind'], dmsh_abi.KIND_TEX_POOL)
        self.assertNotIn('fetch1d', got['cp_t2d_other_cb0_40000000'])


if __name__ == '__main__':
    unittest.main()
