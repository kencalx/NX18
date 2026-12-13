# Xenoblade Chronicles: Definitive Edition – Nintendo Switch 2 Edition: changes to the game's own module.
# Nintendo SDK changes belong to dm/tools/sdk_patches.py.
#
# Monolith's allocator reserves 60 GB of address space with nn::os::AllocateAddressRegion in nninitStartup, then carves a first arena of 4 GB + 128 KB from the start of that
# region and maps and clears its first 128 KB for bookkeeping. An iPhone's alias region cannot hold 60 GB: the SDK refuses it, the game does not check, the region's capacity
# stays 0, the arena's bump fails and the clear is a memset of 0x20000 bytes to null (sdk+0x798ce8 from main+0x9682f0, iPhone run of NX 18 b75f76ecb).
#
# 2.0.0 (main bb7b2f62…, SDK 21.4.4), verified on its decompressed main (same Monolith allocator as 0400453019AA8001):
#   main+0x9c04a0 (16 bytes) sets x0 to the region size, 60 GB (0xf00000000), and branches to the outer-region setup (main+0x966c10), which calls AllocateAddressRegion
#     (returning to main+0x969a64) and stores the size as the region's capacity.
#   main+0x9681c0 (604 bytes) makes the first arena: bumps the outer region by 4 GB + 128 KB + 64 KB - 1 rounded down to 64 KB, subtracts 4 GB + 128 KB to get the arena base,
#     stores 4 GB + 128 KB as the arena's capacity at +0x38, commits its first 128 KB, and clears it with memset(base, 0, 0x20000) (returning to main+0x9682f0).
# The cuts below shrink:
#   - the outer region 60 GB → 12 GB (0x300000000): larger than the 9 GiB app_pool room with mem_map_limit on, so the startup capacity probe stops at the pool and frees
#     everything, while fitting comfortably inside the 16 GB alias region (game.tsv) beside the 64 MB reserve region and the SDK's node area.
#   - the first arena 4 GB + 128 KB → 512 MB + 128 KB (keeping bump, subtraction, and stored capacity consistent).
CUTS = {
    # 2.0.0 main: all six original words are asserted when the build is rewritten (patch_nso.py)
    'bb7b2f62784f5faa1282aa5f5c61ef16': [
        (0x9c04a0, 'e001c0d2', '6000c0d2', 'malloc address region: 60 GB to 12 GB (mov x0,#0xf00000000 -> #0x300000000)'),
        (0x9681d0, 'e98340b2', 'e9ff9fd2', 'first arena bump size, low part: mov x9,#0x1ffffffff -> mov x9,#0xffff'),
        (0x9681dc, '4900a0f2', '4900a4f2', 'first arena bump size: 512 MB + 128 KB + 64 KB - 1 (movk x9,#0x2,lsl#16 -> #0x2002,lsl#16)'),
        (0x96821c, 'ea7b5fb2', 'ea8361b2', 'first arena subtraction, sign extension: mov x10,#-0x200000000 -> #-0x80000000'),
        (0x968224, 'caffbff2', 'caffbbf2', 'first arena subtraction: -(512 MB + 128 KB) (movk x10,#0xfffe,lsl#16 -> #0xdffe,lsl#16)'),
        (0x968234, '2800c0f2', '4800a4f2', 'first arena stored capacity: 512 MB + 128 KB (movk x8,#0x1,lsl#32 -> movk x8,#0x2002,lsl#16)'),
    ],
}

# Read-only survey for future builds (patch_nso.py MATCH_SURVEY)
MATCH_SURVEY = {'main': [
    {'name': 'Monolith malloc region size (60 GB)', 'all': [(0xd2c001e0, 0xffffffe0, 'mov xN,#0xf00000000')], 'most': 8},
    {'name': 'Monolith first arena (4 GB + 128 KB)',
     'all': [(0xf2a00040, 0xffffffe0, 'movk xN,#0x2,lsl#16'), (0xf2c00020, 0xffffffe0, 'movk xN,#0x1,lsl#32')],
     'show': [(0xb24083e0, 0xffffffe0, 'mov xN,#0x1ffffffff'), (0xb25f7be0, 0xffffffe0, 'mov xN,#0xfffffffe00000000'), (0xf2bfffc0, 0xffffffe0, 'movk xN,#0xfffe,lsl#16'),
              (0xd2a00040, 0xffffffe0, 'mov xN,#0x20000')], 'most': 8},
]}

BINDING = [
    {'what': 'malloc region 60 GB → 12 GB and its first arena', 'now': 'game', 'goal': 'game', 'purpose': 'address space',
     'checked': "2.0.0 main (bb7b2f62): verified by disassembly against iPhone crash log (sdk+0x798ce8 from main+0x9682f0)",
     'why': "Monolith's allocator calls nn::os directly, so the SDK's StandardAllocator gate cannot size it; the 12 GB outer region stays above the startup probe's room with mem_map_limit on"},
]
