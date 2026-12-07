# NX 18 Handoff (`x3-preview`)

> **Repo:** `https://github.com/kencalx/NX18.git`  
> **Branch:** `x3-preview` (head before this doc: `c69aeaa`)  
> **Primary rules & architecture:** read [AGENTS.md](AGENTS.md) first (general fixes over per-game workarounds; root causes before edits; never put game files/keys in the repo or home folder; commit as `git -c user.name=Claude -c user.email=noreply@anthropic.com commit`).

---

## 1. Current Goal

Stabilize and optimize **The Legend of Zelda: Ocarina of Time** (Switch 2, update v131072, profile [`0400486024DEC000`](dm/games/0400486024DEC000/README.md)) on **iPhone 18 Pro Max** (`iPhone19,3`, A20 Pro, iOS `24C5058a`) while landing every underlying fix as a **general** host / NVN / shader-chain improvement on `x3-preview`.

Target symptoms from the 2026-12-07 iPhone gameplay logs (`55JV-YFFL`, `NBDB-5B6C`, `9ZUE-ABZH` — all built from pre-`c69aeaa` `a56460165968+dirty`):

1. **Sustain 60 fps without P-core 1.44 GHz CLPC floor stalls or display-link misses** (previously 40–52 fps during 1.44 GHz floor spells and display-link note waits up to 105.3 ms missing `targetTimestamp`).
2. **Cut peak `phys_footprint` (5.5–6.1 GB) and guest-file page-in thrash (18 GB read / 1.39M page-ins over 238 s)**, which drive compressed-memory soft-fault spikes (e.g., `f9082`: 134.1 ms with 4,853 faults and only 5 page-ins) and iOS memory warnings (180 s, 223 s).
3. **Eliminate avoidable residency commits, leaked render targets, and cache churn** (548 MB in `shared textures kept by the sharing table alone`, 250 volatile cache entries / 1,295 MB emptied & remade, repeated feedback-snapshot recreation).

---

## 2. Recent Changes Landed (`c69aeaa` on `x3-preview`)

All changes below are committed on `x3-preview` and verified on Apple M4 Max (`t_chain_lines` 13/13, `t_pool_dying` 21/21, `t_dead_targets` 1,142/1,142, `t_pool_unwire` 144/144, `t_mip_drop` 69/69, `t_cache_volatile` 1,620/1,620, `t_mem_trim` 52/52; Python/lint/doc suite 88/88):

- **`DM_NVN_LINK_NOWAIT` (default on, kept in player builds):** Bounds `metalDisplayLink:needsUpdate:` waits on encode-thread notes (`snap_v`, `up_v`, `sub_v`) to 2 ms before `update.targetTimestamp`; if notes are still late, leaves the frame queued for the next tick (and repeats the last snapshot when `DM_PRESENT_REPEAT=1`) instead of stalling past the deadline. Files: [dm/gfx/nvn/nvn_mtl.m](dm/gfx/nvn/nvn_mtl.m), [dm/gfx/nvn/nvn_rec.h](dm/gfx/nvn/nvn_rec.h), [dm/ios/Sources/player_env.h](dm/ios/Sources/player_env.h), [docs/env_switches.tsv](docs/env_switches.tsv), [docs/reference/frame-rate.md](docs/reference/frame-rate.md#display-link-blocked-on-the-encode-threads-notes).
- **Reclaim `g_addr` ranges on pool finalization & virtual pool drop:** Added `mtl_pool_unaddress` and `g_addr_rem_gen` so finalized pools and dropped virtual pools subtract their address ranges from `g_addr` (preserving sub-ranges still covered by remaining live pools), preventing stale `g_addr` hits from permanently blocking `DM_NVN_UNWIRE_UP`. Also fixed `up_big_src()` double-counting `n_tex_reads` on fallback. Files: [dm/gfx/nvn/nvn_mtl.m](dm/gfx/nvn/nvn_mtl.m), [dm/gfx/nvn/nvn_mtl.h](dm/gfx/nvn/nvn_mtl.h), [dm/gfx/nvn/hle_nvn.c](dm/gfx/nvn/hle_nvn.c), [dm/gfx/tests/t_pool_dying.m](dm/gfx/tests/t_pool_dying.m), [docs/reference/memory.md](docs/reference/memory.md).
- **Preserve `DM_NVN_RT_DEAD` (`tu_rec`) across `tex_upgrade`:** Keyed `g_tu` on `tu_root(t)` and transferred `tu_rec` across `tex_upgrade` / `lz_promote` (including reinterpret `RGBA8 -> R32Uint` atomic upgrades via `NvAtomicRaw`), fixing the leak where upgraded render targets stayed pinned in `g_pkg_share` (`548 MB` / 43 upgrades in `9ZUE-ABZH`). Files: [dm/gfx/nvn/nvn_mtl.m](dm/gfx/nvn/nvn_mtl.m), [dm/gfx/tests/t_dead_targets.m](dm/gfx/tests/t_dead_targets.m), [docs/reference/memory.md](docs/reference/memory.md).
- **Fix feedback-snapshot volatile churn & false `DM_NVN_FB_SNAP_KEEP` re-logging:** Added monotonic timestamp `t` to `fb_cache_t`, requiring both `CV_FB_IDLE_SUBS` (30 subs) and `CV_IDLE_NS` (250 ms) for regular snapshots or `CV_FB_KEEP_IDLE_NS` (2 s) for kept snapshots (at ~8 submits/frame in OoT, 30 subs was only ~60 ms). Stopped `fb_snap_shape()` from re-running `fb_keep_try()` when recreating an emptied kept snapshot (`kp == 1`), which previously re-logged and double-counted `g_fbc_kept` 8 times in 2.7 s. Files: [dm/gfx/nvn/nvn_mtl.m](dm/gfx/nvn/nvn_mtl.m), [dm/gfx/tests/t_cache_volatile.m](dm/gfx/tests/t_cache_volatile.m), [docs/reference/frame-rate.md](docs/reference/frame-rate.md#idle-reuse-cache-memory-counted-in-the-footprint).
- **Fix volatile cache purge-thrash & `rh_heap` non-volatile preference/retry:** In `2M3H-7SGL` (f3900–4200), iOS emptied 682 volatile reuse-cache entries (1,596 MB) in 10 s, driving 1,078 new `MTLHeap`s and 899 residency commits (594.7 ms). `rh_heap()` now prefers non-volatile waiting heaps and retries the next fitting waiting heap on empty before allocating a new heap; `cv_note_empty()` doubles `cv_idle_ns()` (250 ms → 4 s, above `RH_IDLE_NS` = 3 s) after 16 empties within 2 s and halves it back after 30 s calm. Files: [dm/gfx/nvn/nvn_mtl.m](dm/gfx/nvn/nvn_mtl.m), [dm/gfx/tests/t_cache_volatile.m](dm/gfx/tests/t_cache_volatile.m), [docs/reference/frame-rate.md](docs/reference/frame-rate.md#idle-reuse-cache-memory-counted-in-the-footprint).
- **New diagnostics for the next phone log:**
  - `U0` pool residency class (`raw table only, 0 lookups`) in `pool_res_classes()` ([dm/gfx/nvn/nvn_mtl.m](dm/gfx/nvn/nvn_mtl.m), [dm/gfx/tests/t_pool_unwire.m](dm/gfx/tests/t_pool_unwire.m)).
  - `DM_NVN_MIP_DROP` `flags or samples` breakdown now prints `, mask 0x…` and `, samples>1` ([dm/gfx/nvn/nvn_mtl.m](dm/gfx/nvn/nvn_mtl.m), [dm/gfx/tests/t_mip_drop.m](dm/gfx/tests/t_mip_drop.m)).
- **Ocarina of Time `frame_wg on`:** Enabled in [dm/games/0400486024DEC000/game.tsv](dm/games/0400486024DEC000/game.tsv) after the `NBDB-5B6C` A/B run showed P-cores holding 4.53–4.75 GHz longer and recovering twice after 1.44 GHz CLPC dips with 0 skips, 0 errors, and 0 audio underruns. Updated [dm/tools/docs_patches.py](dm/tools/docs_patches.py), [docs/agents/game-patches.md](docs/agents/game-patches.md), and [docs/agents/symptoms.md](docs/agents/symptoms.md).

**Key empirical finding to remember:** On Apple Silicon Metal (`MTLResidencySet`), marking textures or heaps `MTLPurgeableStateVolatile` does **not** immediately subtract them from `phys_footprint` (`9ZUE-ABZH`: `background: 2784 packaged textures, 1499 MB, marked purgeable ...; footprint 5401 -> 5401 MB`, 0 MB drop; verified independently on M4 Max). It only allows the kernel to purge backing pages under pressure (causing remake churn if marked too aggressively).

---

## 3. Open Tasks

### Immediate (requires Mac + iPhone)
1. **Rebuild and sideload the Ocarina of Time IPA from `x3-preview` (`c69aeaa`):** Every phone log so far (`55JV-YFFL`, `NBDB-5B6C`, `9ZUE-ABZH`) came from `a56460165968+dirty` *before* `c69aeaa`. Run cleanly with `DM_NVN_UNWIRE_UP=1` and `DM_NVN_MIP_DROP=1` (avoiding local `DM_NVN_PKG_VOLATILE=1` / `DM_NVN_ENC_POWER=1` experiments).
2. **Read the five target metrics from the new `Documents/log.txt`:**
   - `U0` vs `U2` vs `U3` MB in `[mem] upload-only unwire` (determines how much of the ~1.9 GB wired file-backed pools can be unwired via sub-range raw pool tables).
   - `mask 0x…` and `samples>1` in `mip drop up to frame` (`9ZUE-ABZH` skipped `flags or samples 3719 (1565.2 MB)` and `not a whole mip chain 392 (3791.7 MB)`).
   - `shared textures kept by the sharing table alone` (verify the drop from 300–548 MB after the `tex_upgrade` `RT_DEAD` fix).
   - `display link up to tick`: confirm `commits after the callback's deadline` drops near 0 and check `deferred for encode notes`.
   - Confirm `feedback snapshot ... made again after the idle release` no longer churns and `frame_wg on` sustains P-core clocks.

### Engineering Queue
3. **Sub-range raw pool tables / wired file-backed pool reduction:** Ocarina of Time wires ~4,000–4,350 memory pools (~1.9 GB of file-backed pages), forcing 18 GB of page-ins and 1.2 GB of compressed RAM. Once `U0` vs `U2` is measured, narrow raw pool table wiring to ranges actually addressed by GPU shaders so upload-only pools can be unwired safely.
4. **Expand `DM_NVN_MIP_DROP` safely:** Once `mask 0x…` identifies which NVN texture flags cause the 1.56 GB skip (and why `not a whole mip chain` accounts for 3.79 GB of re-uploads), determine whether non-RT packaged textures with benign flags can drop their top mip level on iOS.
5. **Monitor `idle cache volatile backoff` on the next phone run:** verify the new `cv_note_empty()` backoff + `rh_heap()` non-volatile preference/retry eliminates the 682-empty / 899-residency-commit storm seen in `2M3H-7SGL` f3900–4200.
6. **Pre-merge regression gate:** Before merging `x3-preview` into `main`, run `scripts/regress.py check --games` across 5 local games ([docs/agents/06-dev-loop.md](docs/agents/06-dev-loop.md)).

---

## 4. Independent Workstreams for a Windows PC (RTX 5080 16 GB, 32 CPU Threads, WSL)

Use **WSL2 (Ubuntu 24.04)** for Linux tooling and Windows/CUDA/Vulkan for GPU workloads. Keep any game files or keys outside this repository.

### A. Ready to run independently right now (zero macOS/Xcode dependency)

1. **Python lint ratchet, doc checks, profile & tool tests (WSL — matches CI `ubuntu-24.04`):**
   - CI's Python lint job ([.github/workflows/lint-python.yml](.github/workflows/lint-python.yml)) already runs on `ubuntu-24.04` (with `Darwin` platform pinned in [pyproject.toml](pyproject.toml)).
   - Commands:
     ```bash
     python3 -m pip install -r .github/requirements/lint.txt
     python3 dm/tools/lint_python.py
     python3 dm/tools/docs_symptoms.py && python3 dm/tools/docs_patches.py
     python3 -m unittest dm/tools/tests/test_lint_c.py dm/tools/tests/test_docs.py \
       dm/tools/tests/test_game_profile.py dm/tools/tests/test_player_env.py
     ```
   - Also good for shrinking the legacy Python lint baseline (`dm/tools/lint_python_baseline.tsv`) with `python3 dm/tools/lint_python.py --update`.

2. **Continuous parser fuzzing across 32 CPU threads (WSL — matches CI `ubuntu-24.04`):**
   - [.github/workflows/fuzz.yml](.github/workflows/fuzz.yml) runs `atheris` (libFuzzer) on Ubuntu 24.04 over all `dm/tools/fuzz/fuzz_*.py` harnesses.
   - Commands:
     ```bash
     python3 -m pip install -r .github/requirements/fuzz.txt
     for f in dm/tools/fuzz/fuzz_*.py; do
       python3 "$f" --time 300 --engine atheris --findings "findings/$(basename "$f" .py)"
     done
     python3 -m unittest dm/tools/tests/test_fuzz_corpus.py
     ```
   - Can run long multi-core fuzz campaigns, fix any newly discovered parser crashes/hangs/OOMs, and commit minimized reproducers to `dm/tools/fuzz/corpus`.

3. **Shader translator (`.NET 10` C#), SPIR-V validation & static shader-corpus audits (WSL, 32 CPU threads):**
   - The Maxwell/Ampere→SPIR-V translator ([dm/gfx/tools/dmsh_xlate/Program.cs](dm/gfx/tools/dmsh_xlate/Program.cs)) is C# (.NET 10) and builds natively on Linux (`dotnet build`), paired with Linux `spirv-val` (`spirv-tools`) and SPIRV-Cross.
   - Python shader-chain modules (`dm/gfx/tools/dmsh_*.py` — `dmsh_fetch.py`, `dmsh_facts.py`, `dmsh_vin.py`, `dmsh_pull.py`, `dmsh_geometry.py`, `dmsh_atomic.py`, `dmsh_rewrite.py`) and `dm/gfx/tests/test_*.py` / `dm/tools/tests/test_*.py` (without `DMSH_TEST_METAL=1` / `DMSH_TEST_GPU=1`) can be developed and validated on Linux before final Metal compiler verification on Mac.
   - Note: any change to shader-chain tools still needs `python3 dm/gfx/tools/dmsh_chain.py --header` and a Mac `dmsh_build.py` verification before merge ([AGENTS.md](AGENTS.md)).

4. **Reverse engineering, NSO static analysis & rewriter work (Windows/WSL, 32 CPU threads):**
   - Ghidra headless/GUI + Capstone (`capstone>=5,<6`) + [dm/tools/patch_nso.py](dm/tools/patch_nso.py), [dm/tools/nso_fnmap.py](dm/tools/nso_fnmap.py), and [dm/tools/sdk_patches.py](dm/tools/sdk_patches.py) are completely cross-platform.
   - High-value targets for our current Ocarina of Time goal:
     - Audit OoT's `nvnTextureBuilderSetFlags` / `nvnTexturePool` / `nvnMemoryPool` call sites in `main` to identify why `flags or samples` (1.56 GB) and `not a whole mip chain` (3.79 GB) bypass `DM_NVN_MIP_DROP`, and which pools are genuinely raw-addressed by GPU shaders.
     - Audit hot CPU loops for additional `DM_X18_RENAME` candidates (following [docs/reference/rewriter.md](docs/reference/rewriter.md#x18-blocks-on-the-critical-path-of-a-hot-loop)).
     - Carry `MATCH_CUTS` function fingerprints across game updates and prepare profiles/notes for new Switch titles.

5. **Portable pure-C texture/data-structure unit tests & ASan/UBSan (WSL `clang`):**
   - [dm/gfx/tex/tests/Makefile](dm/gfx/tex/tests/Makefile) builds `t_tex` (block-linear layout & deswizzle) with plain `clang` and `-lm` (no Apple frameworks):
     ```bash
     make -C dm/gfx/tex/tests t_tex && ./dm/gfx/tex/tests/t_tex
     make -C dm/gfx/tex/tests asan
     ```
   - Pure-C algorithm prototypes (interval trees for `g_addr`, hash maps in `nvn_hmap.h`, pool-table diffing) can be stress-tested under Linux ASan/UBSan/TSan on 32 cores before integrating into `nvn_mtl.m`.

6. **Automated iPhone `log.txt` analytics & A/B reporting (WSL/Windows):**
   - [scripts/devlog.py](scripts/devlog.py) and custom Python analysis scripts run natively in WSL/Windows to parse long phone logs (`55JV-YFFL`, `NBDB-5B6C`, `9ZUE-ABZH`, and upcoming `c69aeaa` logs), plotting/correlating footprint curves, `U0`/`U2` residency classes, page-in bursts, soft-fault spikes, and CLPC clock transitions.

7. **RTX 5080 (16 GB VRAM) workloads:**
   - **NVIDIA hardware reference checks (Vulkan / SPIR-V / RenderDoc):** Test translated SPIR-V shaders and edge cases (NaN blending, `textureGatherOffsets`, float/image atomics, uniform bounds, bitfield/conversion rounding) directly on NVIDIA Blackwell hardware to confirm expected NVIDIA/NVN ground-truth semantics vs. Metal workarounds.
   - **Local LLM inference (16 GB VRAM):** Run fast local quantized 14B–24B coding/analysis models for bulk disassembly triage, log-anomaly mining, or doc/codebase Q&A alongside your main coding agent.

### B. Strictly macOS / Xcode / Apple Silicon Only (keep on the Mac + iPhone)

Do **not** attempt these on Windows/WSL — hand them back to the Mac:
- Compiling Objective-C / Metal 4 host code (`dm/host`, `dm/gfx/nvn/nvn_mtl.m`, `dm/ios`, `beam/`)
- Running Apple's Metal compiler (`xcrun metal`, `dmsh_build.py` AIR/metallib output, `host_msl.py`, `own_compilers.py --check-metal`)
- Running Metal 4 GPU unit tests (`dm/gfx/tests/t_*`) and `scripts/regress.py` Mac gameplay runs
- Packing unsigned iOS IPAs (`scripts/build_ipa_from_nsp.py`, `xcodegen`) and Instruments / `xctrace` profiling on iPhone/Mac.
