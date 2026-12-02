# Xenoblade Chronicles X: Definitive Edition – Nintendo Switch 2 Edition: changes to the game's own module.
# Nintendo SDK changes belong to dm/tools/sdk_patches.py.
#
# Monolith's allocator reserves 60 GB of address space with nn::os::AllocateAddressRegion in nninitStartup, then carves a first arena of 4 GB + 128 KB from the start of that
# region and maps and clears its first 128 KB for bookkeeping. An iPhone's alias region cannot hold 60 GB: the SDK refuses it, the game does not check, the region's capacity
# stays 0, the arena's bump fails and the clear is a memset of 0x20000 bytes to null (sdk+0x6d6448 from main+0xae38d0, both iPhone runs of NX 18 904d2c01a, and upstream's
# Mac run with the iPhone's alias region, README.md "Address space").
#
# 2.0.0 (main cecd4049…, SDK 20.5.14), read on its decompressed main (2026-11-28):
#   main+0xadbb84 (16 bytes, reached from nninitStartup through the init thunk at main+0xad6b4c) sets x0 to the region size, 60 GB, and branches to the outer-region setup
#     (main+0xae29e0). That passes it as x1 to main+0xae54a0, which calls AllocateAddressRegion (returning to main+0xae54c4, as upstream measured) and stores the size as the
#     region's capacity. main+0xae54a0 and the 64 MB reserve region's main+0xae5d40 are main's only AllocateAddressRegion callers.
#   main+0xae37a0 (604 bytes, called from main+0xae2afc) makes the first arena: it bumps the outer region by size + 0xffff rounded down to 64 KB (atomic CAS), returns null if the
#     bump passes the capacity, sets the arena base to the new bump + region base - size, stores the arena's capacity at +0x38 and commits its first 128 KB (main+0xae55a0), then
#     clears it (the memset at main+0xae38cc that crashed). The small-object allocator (main+0xae3f00 to main+0xae4300) checks that stored capacity before each commit, and its page
#     table (u16 entries of 64 KB pages) only uses fewer entries in a smaller arena.
# The Switch 1 program 0100453019AA8000 has the same logic (upstream NXNative b32d0bf3b, by seedds, cut it there); this build's two functions are other code (PAC, 92 bytes
# shorter, the five arena words at other offsets), so upstream's Switch 1 fingerprints never match it. The cuts below are this build's, with upstream's replacement words:
#   the outer region 60 GB → 12 GB, not upstream's 4 GB. The startup probe in main+0xae54a0 maps pages in 1 MB steps from the region's base up to its size before the first arena
#     is carved, and keeps the size it reached only when a map fails; if every map up to the region's size succeeds, the whole region stays mapped and the probed size reads 0.
#     With mem_map_limit on and the 9 GiB app_pool (game.tsv), a 12 GB region is larger than the pool's room (about 8.8 GiB at boot), so the probe stops at the pool and frees
#     everything, as on a Switch 2; a region of 9 GiB or less (upstream's 4 GB included) would not. The 8.01 GiB "opened pages" upstream measured on the Mac in the first
#     15 seconds is very likely this probe, not the game's use (README.md "Address space"). Keep the outer region above the pool's room if app_pool or mem_map_limit change.
#   the first arena 4 GB + 128 KB → 512 MB + 128 KB (upstream's, with the bump, the subtraction and the stored capacity kept consistent: base = region base, as before).
#     If it fills, the small-object allocator returns null and a later crash follows; the profile's README lists the larger variants.
# The 12 GB region and the 64 MB one fit the profile's 16 GB alias region (game.tsv) beside the SDK's node area.
CUTS = {
    # 2.0.0 main: the six original words are asserted when the build is rewritten (patch_nso.py), any mismatch stops it
    'cecd404955035a51747c746cfa652e10': [
        (0xadbb84, 'e001c0d2', '6000c0d2', 'malloc address region: 60 GB to 12 GB (mov x0,#0xf00000000 -> #0x300000000)'),
        (0xae37b0, 'e98340b2', 'e9ff9fd2', 'first arena bump size, low part: mov x9,#0x1ffffffff -> mov x9,#0xffff'),
        (0xae37bc, '4900a0f2', '4900a4f2', 'first arena bump size: 512 MB + 128 KB + 64 KB - 1 (movk x9,#0x2,lsl#16 -> #0x2002,lsl#16)'),
        (0xae37f8, 'ea7b5fb2', 'ea8361b2', 'first arena subtraction, sign extension: mov x10,#-0x200000000 -> #-0x80000000'),
        (0xae3804, 'caffbff2', 'caffbbf2', 'first arena subtraction: -(512 MB + 128 KB) (movk x10,#0xfffe,lsl#16 -> #0xdffe,lsl#16)'),
        (0xae3814, '2800c0f2', '4800a4f2', 'first arena stored capacity: 512 MB + 128 KB (movk x8,#0x1,lsl#32 -> movk x8,#0x2002,lsl#16)'),
    ],
}

# The same cuts by function, for a later build of this program with the same two functions (word for word, with the same direct callees): built with nso_match.patch_recipe from
# 2.0.0's cuts above and checked to match there exactly once and give them back. Upstream's Switch 1 rule (696- and 16-byte fingerprints) is retired: it is another program's
# code and cannot match this one. A build where this misses has a red "function patch ... skipped" line in rewrite_main.log and the survey below
MATCH_CUTS = {'main': [
    {'name': 'Monolith malloc region and first arena', 'functions': [
        {'size': 16, 'fingerprints': ['05434e5717139c8b8a8da0123b9ab4f78e7af757ee67cb86c446b4a027f0741d'], 'cuts': [
            (0x0, 'e001c0d2', '6000c0d2', 'malloc address region: 60 GB to 12 GB (as 2.0.0 main+0xadbb84)'),
        ]},
        {'size': 604, 'fingerprints': ['aa8756fd14c0b5bf53405cfcf03047baad5afb53c780c9845f1e2cacb4ecf1ab'], 'cuts': [
            (0x10, 'e98340b2', 'e9ff9fd2', 'first arena bump size, low part: mov x9,#0xffff (as 2.0.0 main+0xae37b0)'),
            (0x1c, '4900a0f2', '4900a4f2', 'first arena bump size: 512 MB + 128 KB + 64 KB - 1 (as 2.0.0 main+0xae37bc)'),
            (0x58, 'ea7b5fb2', 'ea8361b2', 'first arena subtraction, sign extension (as 2.0.0 main+0xae37f8)'),
            (0x64, 'caffbff2', 'caffbbf2', 'first arena subtraction: -(512 MB + 128 KB) (as 2.0.0 main+0xae3804)'),
            (0x74, '2800c0f2', '4800a4f2', 'first arena stored capacity: 512 MB + 128 KB (as 2.0.0 main+0xae3814)'),
        ]},
    ]},
]}

# Read only (patch_nso.py MATCH_SURVEY): when the rule above misses a build, the rewrite log lists the functions holding these instructions, any register. On 2.0.0 the 60 GB
# pattern finds three functions, and only the 16-byte one passes it to AllocateAddressRegion (the other two store it beside a table filled with -1: not cuts); the first-arena
# patterns find one function
MATCH_SURVEY = {'main': [
    {'name': 'Monolith malloc region size (60 GB)', 'all': [(0xd2c001e0, 0xffffffe0, 'mov xN,#0xf00000000')], 'most': 8},
    {'name': 'Monolith first arena (4 GB + 128 KB)',
     'all': [(0xf2a00040, 0xffffffe0, 'movk xN,#0x2,lsl#16'), (0xf2c00020, 0xffffffe0, 'movk xN,#0x1,lsl#32')],
     'show': [(0xb24083e0, 0xffffffe0, 'mov xN,#0x1ffffffff'), (0xb25f7be0, 0xffffffe0, 'mov xN,#0xfffffffe00000000'), (0xf2bfffc0, 0xffffffe0, 'movk xN,#0xfffe,lsl#16'),
              (0xd2a00040, 0xffffffe0, 'mov xN,#0x20000')], 'most': 8},
]}

BINDING = [
    {'what': 'malloc region 60 GB → 12 GB and its first arena', 'now': 'game', 'goal': 'game', 'purpose': 'address space',
     'checked': "2.0.0 main (cecd4049): the function rule matches each function once and gives back the registered cuts, 2026-11-28; not yet run past nninitStartup",
     'why': "Monolith's allocator calls nn::os directly, so the SDK's StandardAllocator gate cannot size it; its sizes span two functions matched atomically. 2.0.0's cuts are "
            "registered, and the same rule by function carries them to a later build with the same code; the 12 GB outer region stays above the startup probe's room"},
]
