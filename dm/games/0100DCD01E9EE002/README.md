# LUNAR 2 Eternal Blue (`0100DCD01E9EE002`)

Program 2 of [LUNAR Remastered Collection](../0100DCD01E9EE000/README.md), Switch 1.0.3 (`v196608`). Select it through the collection launcher. The [profile](game.tsv) reserves 3.5 GiB of address space to accommodate a 2,816 MiB heap region alongside 632 MiB of main BSS.

## Mac check

The shader split found 20 shaders. Choose **LUNAR 2 Remastered Mode**. After the [control memory fix](../0100DCD01E9EE000/README.md#separate-command-control-memory-from-blend-states), the logos and opening movie were visible. The movie measured 59.1–59.8 FPS over four 300-frame windows. The check stopped during the opening credits, before playable movement.

The allocator at `main+0x156b90` supplies two 1 MiB blocks. The [patch](patches.py) changes the cursor load at `+0x159330` and replaces the writeback at `+0x15934c`. Before the fix a watch at heap offset `0x9f7000c8` caught the command entry replacing `0x482040410`. Disabling the vertex buffer cache left the screen black. With the fix, calls to `AddControlMemory` used disjoint 1 KiB ranges and the final draw at frame 150 retained `0x482040410`.

## Ported from upstream

This profile comes from upstream [NXNative](https://github.com/seedds/nxnative) (MIT), commits `d7b8ee5f0`, where the testing above was done. It has not yet been run on NX 18. Upstream commits no shader tables, so each build takes them from its own split (`tables_from split`).
