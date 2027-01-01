import io
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
TOOLS = HERE.parent
REPO = TOOLS.parents[1]
if str(TOOLS) not in sys.path:
    sys.path.insert(0, str(TOOLS))

import virtual_cart_tool as vct


class TestVirtualCartTool(unittest.TestCase):
    def test_read_dmsh_chain_repo_header(self):
        chain = vct.read_dmsh_chain(REPO)
        self.assertRegex(chain, r"^[0-9a-f]{12}$")

    def test_read_dmsh_chain_custom_header(self):
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            hdr = repo / "dm/gfx/nvn/dmsh_chain.h"
            hdr.parent.mkdir(parents=True)
            hdr.write_text('#define DMSH_CHAIN "deadbeef1234"\n', encoding="utf-8")
            self.assertEqual(vct.read_dmsh_chain(repo), "deadbeef1234")

    def test_read_dmsh_chain_missing_macro_raises(self):
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            hdr = repo / "dm/gfx/nvn/dmsh_chain.h"
            hdr.parent.mkdir(parents=True)
            hdr.write_text("// no macro here\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                vct.read_dmsh_chain(repo)

    def test_build_runtime_profile_json(self):
        with tempfile.TemporaryDirectory() as td:
            pdir = Path(td)
            (pdir / "game.tsv").write_text(
                "\n".join(
                    [
                        "# comment line",
                        "title_id\t010015100B514000",
                        "name\tTest Game",
                        "graphics_api\tnvn",
                        "depth_mode\tzero",
                        "romfs_marker\tSystem/Boot.bin",
                        "modules\tmain sdk",
                        "build\tv0\t1.0.0\tmain=AAAABBBBCCCCDDDD\tsdk=1111222233334444",
                        "build\tv65536\t1.0.1\tmain=EEEEFFFF00001111",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            rp = vct.build_runtime_profile_json(pdir, "010015100b514000")
            self.assertEqual(rp["schema"], 1)
            self.assertEqual(rp["title_id"], "010015100B514000")
            self.assertEqual(rp["name"], "Test Game")
            self.assertEqual(rp["graphics_api"], "nvn")
            self.assertEqual(rp["depth_mode"], "zero")
            self.assertEqual(rp["romfs_marker"], "System/Boot.bin")
            self.assertEqual(rp["modules"], ["main", "sdk"])
            self.assertEqual(rp["builds"]["v0"]["display"], "1.0.0")
            self.assertEqual(rp["builds"]["v0"]["main"], "AAAABBBBCCCCDDDD")
            self.assertEqual(rp["builds"]["v65536"]["main"], "EEEEFFFF00001111")
            self.assertEqual(len(rp["rows"]["build"]), 2)

    def test_build_playable_manifest(self):
        m = vct.build_playable_manifest(
            chain="abc123def456",
            default_version="v65536",
            versions={
                "v65536": {
                    "version": 65536,
                    "build_id": "AAAABBBBCCCCDDDD",
                    "modules": ["main"],
                    "has_patched": True,
                    "has_profile": True,
                    "has_mac_shaders": True,
                    "has_ios_shaders": False,
                    "has_jit": False,
                }
            },
            media_files=["logo.png", "art.jpg", "art.jpg"],
            cheat_files=["AAAABBBBCCCCDDDD.txt"],
            built_at="2026-12-28T04:00:00Z",
        )
        self.assertEqual(m["schema"], 1)
        self.assertEqual(m["dmsh_chain"], "abc123def456")
        self.assertEqual(m["built_at"], "2026-12-28T04:00:00Z")
        self.assertEqual(m["default_version"], "v65536")
        self.assertEqual(m["media_files"], ["art.jpg", "logo.png"])
        self.assertEqual(m["cheat_files"], ["AAAABBBBCCCCDDDD.txt"])

    def test_can_use_fast_path(self):
        manifest = vct.build_playable_manifest(
            chain="3215c1b350a0",
            default_version="v0",
            versions={
                "v0": {
                    "version": 0,
                    "build_id": "0123456789ABCDEF",
                    "modules": ["main"],
                    "has_patched": True,
                    "has_profile": True,
                    "has_mac_shaders": True,
                    "has_ios_shaders": True,
                    "has_jit": False,
                },
                "v65536": {
                    "version": 65536,
                    "build_id": "FEDCBA9876543210",
                    "modules": ["main"],
                    "has_patched": True,
                    "has_profile": True,
                    "has_mac_shaders": False,
                    "has_ios_shaders": True,
                    "has_jit": False,
                },
            },
            media_files=[],
            cheat_files=[],
        )
        self.assertTrue(vct.can_use_fast_path(manifest, "3215c1b350a0", "v0", need_mac_shaders=True))
        self.assertFalse(vct.can_use_fast_path(manifest, "000000000000", "v0", need_mac_shaders=True))
        self.assertFalse(vct.can_use_fast_path(manifest, "3215c1b350a0", "v65536", need_mac_shaders=True))
        self.assertTrue(vct.can_use_fast_path(manifest, "3215c1b350a0", "v65536", need_mac_shaders=False))
        self.assertFalse(vct.can_use_fast_path(manifest, "3215c1b350a0", "v999", need_mac_shaders=False))
        self.assertFalse(vct.can_use_fast_path(None, "3215c1b350a0", "v0"))

    def test_stage_nx18_tree_filters_detritus_and_writes_manifest(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            profile_src = root / "prof_src"
            patched_src = root / "patched_src"
            media_src = root / "media_src"
            cheats_src = root / "cheats_src"
            for d in (profile_src, patched_src, media_src / "controls", cheats_src):
                d.mkdir(parents=True)

            (profile_src / "game.tsv").write_text("title_id\t0100000000010000\nname\tSample\n", encoding="utf-8")
            (profile_src / "shader_map.tsv").write_text("# map\n", encoding="utf-8")
            (profile_src / "ignored.txt").write_text("skip\n", encoding="utf-8")

            (patched_src / "main.patched.bin").write_bytes(b"PATCHED")
            (patched_src / "main.fixups.tsv").write_text("fix\n", encoding="utf-8")
            (patched_src / ".DS_Store").write_bytes(b"junk")
            (patched_src / "._main.patched.bin").write_bytes(b"junk")
            (patched_src / "random.tmp").write_bytes(b"skip")

            (media_src / "art.jpg").write_bytes(b"JPG")
            (media_src / ".DS_Store").write_bytes(b"junk")
            (media_src / "._art.jpg").write_bytes(b"junk")
            (media_src / "controls" / "touch_layout.txt").write_text("layout\n", encoding="utf-8")
            (media_src / "controls" / "._touch_layout.txt").write_bytes(b"junk")

            (cheats_src / "0123456789ABCDEF.txt").write_text("[Cheat]\n", encoding="utf-8")
            (cheats_src / "._0123456789ABCDEF.txt").write_bytes(b"junk")

            mac_img = root / "mac.img"
            ios_img = root / "ios.img"
            mac_img.write_bytes(b"MACIMG")
            ios_img.write_bytes(b"IOSIMG")

            out_dir = root / "staged" / "nx18"
            result = vct.stage_nx18_tree(
                out_dir,
                chain="3215c1b350a0",
                default_version="v0",
                versions={
                    "v0": {
                        "version": 0,
                        "build_id": "0123456789ABCDEF",
                        "title_id": "0100000000010000",
                        "profile_dir": profile_src,
                        "patched_dir": patched_src,
                        "msl_mac": mac_img,
                        "msl_ios": ios_img,
                    }
                },
                media_dir=media_src,
                cheats_dir=cheats_src,
                built_at="2026-12-28T04:00:00Z",
            )
            self.assertEqual(result, out_dir)
            self.assertTrue((out_dir / "manifest.json").is_file())
            self.assertTrue((out_dir / "versions/v0/profile/runtime_profile.json").is_file())
            self.assertFalse((out_dir / "versions/v0/profile/ignored.txt").exists())
            self.assertTrue((out_dir / "versions/v0/patched/main.patched.bin").is_file())
            self.assertFalse((out_dir / "versions/v0/patched/random.tmp").exists())
            self.assertTrue((out_dir / "versions/v0/msl_mac/b-3215c1b350a0.img").is_file())
            self.assertTrue((out_dir / "versions/v0/msl_ios/b-3215c1b350a0.img").is_file())

            # Ensure no detritus leaked anywhere
            all_names = [p.name for p in out_dir.rglob("*")]
            self.assertFalse(any(vct.is_detritus(n) for n in all_names), all_names)

            manifest = json.loads((out_dir / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual(manifest["media_files"], ["art.jpg", "controls/touch_layout.txt"])
            self.assertEqual(manifest["cheat_files"], ["0123456789ABCDEF.txt"])
            v0 = manifest["versions"]["v0"]
            self.assertTrue(v0["has_patched"])
            self.assertTrue(v0["has_profile"])
            self.assertTrue(v0["has_mac_shaders"])
            self.assertTrue(v0["has_ios_shaders"])
            self.assertFalse(v0["has_jit"])
            self.assertEqual(v0["modules"], ["main"])

    def test_reporter_json_events(self):
        buf = io.StringIO()
        rep = vct.Reporter(mode="json", stream=buf)
        rep.stage(1, 3, "Pack .nx", "scanning")
        rep.progress(1, "Pack .nx", "packing", 0.5)
        rep.say("hello")
        rep.game(
            title_id="010015100B514000",
            name="Test Game",
            version="v0",
            bundle_id="org.nx18.010015100b514000",
            out="/tmp/game.nx",
            icon=None,
            build="AAAABBBBCCCCDDDD",
        )
        events = [json.loads(line) for line in buf.getvalue().splitlines()]
        self.assertEqual([e["ev"] for e in events], ["stage", "progress", "say", "game"])
        self.assertEqual(events[0], {"ev": "stage", "k": 1, "n": 3, "name": "Pack .nx", "step": "scanning"})
        self.assertEqual(events[1], {"ev": "progress", "k": 1, "name": "Pack .nx", "step": "packing", "frac": 0.5})
        self.assertEqual(events[2], {"ev": "say", "msg": "hello"})
        self.assertEqual(events[3]["title_id"], "010015100B514000")
        self.assertEqual(events[3]["build"], "AAAABBBBCCCCDDDD")

    def test_cli_help_subcommands(self):
        script = TOOLS / "virtual_cart_tool.py"
        for args in (["--help"], ["build-playable-cart", "--help"], ["enrich-cart", "--help"], ["load-mac", "--help"]):
            r = subprocess.run([sys.executable, str(script), *args], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, msg=f"args={args} stderr={r.stderr}")
            self.assertTrue(r.stdout.strip())

    def test_build_playable_cart_data_only_switch2_standalone_dump_without_keys(self):
        import struct

        nx18_fast = vct.find_nx18_fast(REPO)
        if not nx18_fast.is_file():
            self.skipTest("nx18-fast binary not built yet")

        tid = 0x040041E0212AE000
        npdm = bytearray(0xB0)
        npdm[0:4] = b"META"
        struct.pack_into("<II", npdm, 0x70, 0x80, 0x30)
        npdm[0x80:0x84] = b"ACI0"
        struct.pack_into("<Q", npdm, 0x90, tid)

        # Minimal valid NSO0 header (>= 0x60 bytes) with a build ID
        main_nso = bytearray(0x100)
        main_nso[0:4] = b"NSO0"
        main_nso[0x40:0x60] = bytes(range(32))

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            dump = root / "Fast Fusion"
            (dump / "updates" / "262144" / "exefs").mkdir(parents=True)
            (dump / "updates" / "262144" / "romfs").mkdir(parents=True)
            (dump / "updates" / "262144" / "exefs" / "main.npdm").write_bytes(npdm)
            (dump / "updates" / "262144" / "exefs" / "main").write_bytes(main_nso)
            (dump / "updates" / "262144" / "romfs" / "track.dat").write_bytes(b"FAST_FUSION_TRACK_DATA")

            out_nx = root / "Fast Fusion.nx"
            work_dir = root / "work"
            script = TOOLS / "virtual_cart_tool.py"
            r = subprocess.run(
                [
                    sys.executable,
                    str(script),
                    "build-playable-cart",
                    str(dump),
                    "--out-nx",
                    str(out_nx),
                    "--work-dir",
                    str(work_dir),
                    "--targets",
                    "data-only",
                    "--progress",
                    "json",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r.returncode, 0, msg=f"stdout={r.stdout}\nstderr={r.stderr}")
            self.assertTrue(out_nx.is_file())
            events = [json.loads(line) for line in r.stdout.splitlines() if line.strip().startswith("{")]
            game_evs = [e for e in events if e.get("ev") == "game"]
            self.assertEqual(len(game_evs), 1)
            self.assertEqual(game_evs[0]["title_id"], "040041E0212AE000")
            self.assertEqual(game_evs[0]["version"], "v262144")

    def test_staged_extracted_profile_preserves_title_id_not_profile(self):
        import os
        import game as gamemod

        self.assertTrue(vct.is_runtime_profile_file("patches.py"))
        self.assertTrue(vct.is_runtime_profile_file("bf_want.tsv"))
        self.assertTrue(vct.is_runtime_profile_file("pso_manifest.tsv.gz"))
        self.assertFalse(vct.is_runtime_profile_file("README.md"))
        self.assertFalse(vct.is_runtime_profile_file("smoke.tsv"))
        self.assertFalse(vct.is_runtime_profile_file(".DS_Store"))
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src_prof = root / "nx18" / "versions" / "v262144" / "profile"
            src_prof.mkdir(parents=True)
            (src_prof / "game.tsv").write_text(
                "title_id\t040041E0212AE000\nname\tFast Fusion\n", encoding="utf-8"
            )
            (src_prof / "patches.py").write_text("# patches\n", encoding="utf-8")

            prof_parent = root / "nx18_games"
            prof_dir = prof_parent / "040041E0212AE000"
            prof_dir.mkdir(parents=True)
            vct._copy_tree_filtered(src_prof, prof_dir)

            old_dir = os.environ.get("DM_GAMES_DIR")
            old_first = os.environ.get("DM_GAMES_FIRST")
            try:
                os.environ["DM_GAMES_DIR"] = str(prof_parent)
                os.environ["DM_GAMES_FIRST"] = "1"
                g = gamemod.load("040041E0212AE000")
                self.assertEqual(g.id, "040041E0212AE000")
                self.assertEqual(g.get("name"), "Fast Fusion")
                self.assertTrue((g.dir / "patches.py").is_file())
            finally:
                if old_dir is None:
                    os.environ.pop("DM_GAMES_DIR", None)
                else:
                    os.environ["DM_GAMES_DIR"] = old_dir
                if old_first is None:
                    os.environ.pop("DM_GAMES_FIRST", None)
                else:
                    os.environ["DM_GAMES_FIRST"] = old_first

    def test_enrich_cart_cleans_transient_overlay_staging_dir(self):
        nx18_fast = vct.find_nx18_fast(REPO)
        fixture = REPO / "dm/tools/tests/fixtures/nx/mixed_raw_zstd.nx"
        if not nx18_fast.is_file() or not fixture.is_file():
            self.skipTest("nx18-fast binary or fixture missing")

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            nx_copy = root / "sample.nx"
            nx_copy.write_bytes(fixture.read_bytes())
            work_dir = root / "work"
            art_file = root / "art.jpg"
            art_file.write_bytes(b"\xff\xd8\xff\xd9")

            script = TOOLS / "virtual_cart_tool.py"
            r = subprocess.run(
                [
                    sys.executable,
                    str(script),
                    "enrich-cart",
                    str(nx_copy),
                    "--work-dir",
                    str(work_dir),
                    "--art",
                    str(art_file),
                    "--progress",
                    "json",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r.returncode, 0, msg=f"stdout={r.stdout}\nstderr={r.stderr}")
            self.assertFalse((work_dir / "nx18_enrich").exists(), "nx18_enrich staging folder should be cleaned up")

    def test_stage_nx18_tree_copies_variants_and_canonicalizes_modules_excluding_nros(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            prof_src = root / "prof"
            patched_src = root / "patched"
            prof_src.mkdir()
            patched_src.mkdir()

            # Case 1: without game.tsv modules row, exclude nro.tsv stems and sort in ExeFS order
            (prof_src / "game.tsv").write_text("title_id\t0100111122220000\nname\tNroTest\n", encoding="utf-8")
            (patched_src / "nro.tsv").write_text("plugin_nro\t1\n", encoding="utf-8")
            for stem in ("sdk", "subsdk10", "subsdk2", "subsdk0", "main", "rtld", "plugin_nro"):
                (patched_src / f"{stem}.patched.bin").write_bytes(b"BIN")
                (patched_src / f"{stem}.fixups.tsv").write_text("# fix\n", encoding="utf-8")
            (patched_src / "main.variants").write_bytes(b"60FPS_VARIANT")

            out1 = root / "staged1" / "nx18"
            vct.stage_nx18_tree(
                out1,
                chain="3215c1b350a0",
                default_version="v0",
                versions={
                    "v0": {
                        "version": 0,
                        "title_id": "0100111122220000",
                        "profile_dir": prof_src,
                        "patched_dir": patched_src,
                    }
                },
            )
            self.assertTrue((out1 / "versions/v0/patched/main.variants").is_file())
            man1 = json.loads((out1 / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual(
                man1["versions"]["v0"]["modules"],
                ["rtld", "main", "subsdk0", "subsdk2", "subsdk10", "sdk"],
            )

            # Case 2: with game.tsv modules row, honor its exact order
            (prof_src / "game.tsv").write_text(
                "title_id\t0100111122220000\nname\tNroTest\nmodules\tmain sdk\n",
                encoding="utf-8",
            )
            out2 = root / "staged2" / "nx18"
            vct.stage_nx18_tree(
                out2,
                chain="3215c1b350a0",
                default_version="v0",
                versions={
                    "v0": {
                        "version": 0,
                        "title_id": "0100111122220000",
                        "profile_dir": prof_src,
                        "patched_dir": patched_src,
                    }
                },
            )
            man2 = json.loads((out2 / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual(man2["versions"]["v0"]["modules"], ["main", "sdk"])

    def test_stamp_ios_team_signature_encodes_nxcspat2_and_metadata(self):
        nx18_fast = vct.find_nx18_fast(REPO)
        if not nx18_fast.is_file():
            self.skipTest("nx18-fast binary not built yet")

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            patched = root / "patched"
            sigs_out = root / "sigs"
            patched.mkdir()
            (patched / "main.patched.bin").write_bytes(b"\x42" * 0x10000)
            (patched / "main.fixups.tsv").write_text(
                "# TEXT_END 3000\n# KEY_PAGE_OFF 4000\n# KEY_PAGE_SIZE 4000\n# PATCH_OFF 8000\n",
                encoding="utf-8",
            )
            entry = vct.stamp_ios_team_signature(
                nx18_fast,
                patched,
                ["main"],
                "0100111122220000",
                "v0",
                sigs_out,
                identity="-",
                team_id="TEAMTEST99",
                signed_mode="xcode-team",
            )
            self.assertEqual(entry["team_id"], "TEAMTEST99")
            self.assertEqual(len(entry["signed_sha256"]), 64)
            self.assertEqual(len(entry["cdhash"]), 40)
            self.assertRegex(entry["lc_uuid"], r"^[0-9A-F-]{36}$")
            nxcs_file = sigs_out / "TEAMTEST99.nxcs"
            self.assertTrue(nxcs_file.is_file())
            self.assertEqual(nxcs_file.read_bytes()[:8], b"NXCSPAT2")

    def test_run_json_streaming_surfaces_child_red_error_instead_of_python3_failed(self):
        buf = io.StringIO()
        rep = vct.Reporter(mode="json", stream=buf)
        cmd = [
            sys.executable,
            "-c",
            'import json, sys; '
            'print(json.dumps({"ev": "say", "msg": "[RED] Bayonetta 3.nx: no snapshot holds the game files"}), flush=True); '
            'sys.exit(1)',
        ]
        with self.assertRaises(vct.ToolError) as ctx:
            vct._run_json_streaming(cmd, rep, stage_k=2, stage_name="Build Mac artifacts")
        self.assertIn("no snapshot holds the game files", str(ctx.exception))
        self.assertNotIn("python3 failed", str(ctx.exception))

    def test_build_playable_cart_cleans_up_new_out_nx_on_later_stage_failure(self):
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src = root / "input.nx"
            src.write_bytes(b"FAKE_NX_SOURCE")
            out_nx = root / "Bayonetta 3.nx"
            work_dir = root / "work"

            args = vct.build_parser().parse_args(
                [
                    "build-playable-cart",
                    str(src),
                    "--out-nx",
                    str(out_nx),
                    "--work-dir",
                    str(work_dir),
                    "--targets",
                    "mac",
                    "--progress",
                    "json",
                ]
            )
            fake_inspect = {
                "applications": [
                    {
                        "title_id": "01004A4010FEA000",
                        "name": "Bayonetta 3",
                        "versions": [{"version": 131072, "display_version": "1.2.0"}],
                    }
                ]
            }
            with (
                mock.patch.object(vct, "find_nx18_fast", return_value=Path("/bin/true")),
                mock.patch.object(vct, "_inspect_nx", return_value=fake_inspect),
                mock.patch.object(
                    vct,
                    "_run_json_streaming",
                    side_effect=vct.ToolError("simulated stage 2 failure"),
                ),
            ):
                with self.assertRaises(vct.ToolError) as ctx:
                    vct.cmd_build_playable_cart(args)
            self.assertIn("simulated stage 2 failure", str(ctx.exception))
            self.assertFalse(out_nx.exists(), "newly created out_nx must be removed when a later stage fails")
            self.assertTrue(src.exists(), "original source must never be deleted")

    def test_stage_nx18_tree_preserves_pso_gpu_archives(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            pso_src = root / "pso_src" / "apple-a18-pro"
            pso_src.mkdir(parents=True)
            (pso_src / "pb00000_offline.mtl4a").write_bytes(b"FAKE_MTL4A")
            (pso_src / "dmsh_chain.txt").write_text("3215c1b350a0", encoding="utf-8")
            (pso_src / "ignored.tmp").write_bytes(b"IGNORE")

            stage_out = root / "stage" / "nx18"
            vct.stage_nx18_tree(
                stage_out,
                chain="3215c1b350a0",
                default_version="v0",
                versions={
                    "v0": {
                        "version": 0,
                        "build_id": "AABBCCDD",
                        "title_id": "0100111122220000",
                        "pso_dir": root / "pso_src",
                    }
                },
            )
            dst_mtl4 = stage_out / "versions" / "v0" / "pso" / "apple-a18-pro" / "pb00000_offline.mtl4a"
            dst_chain = stage_out / "versions" / "v0" / "pso" / "apple-a18-pro" / "dmsh_chain.txt"
            dst_tmp = stage_out / "versions" / "v0" / "pso" / "apple-a18-pro" / "ignored.tmp"
            self.assertTrue(dst_mtl4.is_file())
            self.assertTrue(dst_chain.is_file())
            self.assertFalse(dst_tmp.exists())

    def test_build_playable_cart_data_only_seals_legacy_nxar_to_n18c(self):
        nx18_fast = vct.find_nx18_fast(REPO)
        fixture = REPO / "dm/tools/tests/fixtures/nx/mixed_raw_zstd.nx"
        if not nx18_fast.is_file() or not fixture.is_file():
            self.skipTest("nx18-fast binary or fixture missing")

        self.assertEqual(fixture.read_bytes()[:4], b"NXAR")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src_nx = root / "legacy.nx"
            src_nx.write_bytes(fixture.read_bytes())
            out_nx = root / "sealed.nx"
            work_dir = root / "work"
            script = TOOLS / "virtual_cart_tool.py"
            r = subprocess.run(
                [
                    sys.executable,
                    str(script),
                    "build-playable-cart",
                    str(src_nx),
                    "--out-nx",
                    str(out_nx),
                    "--work-dir",
                    str(work_dir),
                    "--targets",
                    "data-only",
                    "--progress",
                    "json",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r.returncode, 0, msg=f"stdout={r.stdout}\nstderr={r.stderr}")
            data = out_nx.read_bytes()
            self.assertEqual(data[:4], b"N18C")
            self.assertEqual(data[228:236], b"NX18S001")
            info = vct._inspect_nx(nx18_fast, out_nx)
            self.assertTrue(info.get("is_nx18_sealed"))

    def test_stage_nx18_tree_preserves_other_versions(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            stage_out = root / "stage" / "nx18"
            existing_v0 = {
                "version": 0,
                "build_id": "11112222",
                "modules": ["main", "sdk"],
                "has_patched": True,
                "has_profile": True,
                "has_mac_shaders": True,
                "has_ios_shaders": False,
                "has_jit": False,
                "has_html": False,
            }
            vct.stage_nx18_tree(
                stage_out,
                chain="3215c1b350a0",
                default_version="v65536",
                versions={
                    "v65536": {
                        "version": 65536,
                        "build_id": "33334444",
                        "title_id": "0100111122220000",
                    }
                },
                preserve_versions={"v0": existing_v0, "v65536": {"version": 65536, "build_id": "OLD"}},
            )
            man = json.loads((stage_out / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual(man["default_version"], "v65536")
            self.assertIn("v0", man["versions"])
            self.assertEqual(man["versions"]["v0"]["build_id"], "11112222")
            self.assertIn("v65536", man["versions"])
            self.assertEqual(man["versions"]["v65536"]["build_id"], "33334444")

    def test_resolve_pso_manifest_for_offline_unpacks_gz(self):
        import gzip

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            prof = root / "prof"
            work = root / "work"
            prof.mkdir()
            work.mkdir()

            # Neither plain nor .gz -> None
            self.assertIsNone(vct._resolve_pso_manifest_for_offline(prof, work))

            # Only .tsv.gz -> decompressed plain UTF-8 manifest under work/pso/
            sample = "C\t1111111111111111\n"
            with gzip.open(prof / "pso_manifest.tsv.gz", "wb") as f:
                f.write(sample.encode("utf-8"))
            unpacked = vct._resolve_pso_manifest_for_offline(prof, work)
            self.assertEqual(unpacked, work / "pso" / "pso_manifest.tsv")
            assert unpacked is not None
            self.assertEqual(unpacked.read_text(encoding="utf-8"), sample)

            # Plain .tsv present -> None (pso_offline.py reads plain table directly)
            (prof / "pso_manifest.tsv").write_text(sample, encoding="utf-8")
            self.assertIsNone(vct._resolve_pso_manifest_for_offline(prof, work))

    def test_reporter_and_streaming_forward_rich_telemetry(self):
        buf = io.StringIO()
        rep = vct.Reporter(mode="json", stream=buf)
        rep.progress(
            2,
            "Build Mac artifacts",
            "Compiling Metal shaders",
            0.5,
            done=412,
            total=1280,
            unit="shaders",
            eta=18.5,
            elapsed=24.0,
            rate_bps=125_000_000,
            blocks=4096,
            dedup_saved_bytes=67_108_864,
        )
        ev = json.loads(buf.getvalue().strip())
        self.assertEqual(ev["done"], 412)
        self.assertEqual(ev["total"], 1280)
        self.assertEqual(ev["unit"], "shaders")
        self.assertEqual(ev["eta"], 18.5)
        self.assertEqual(ev["rate_bps"], 125_000_000)
        self.assertEqual(ev["blocks"], 4096)
        self.assertEqual(ev["dedup_saved_bytes"], 67_108_864)

        # Verify _run_json_streaming maps child multi-stage progress monotonically,
        # forwards telemetry fields, and renames literal "Complete" steps.
        child_py = (
            "import json, sys\n"
            "lines = [\n"
            "  {'ev': 'stage', 'k': 1, 'n': 2, 'name': 'Extract', 'step': 'v0'},\n"
            "  {'ev': 'progress', 'k': 1, 'name': 'Extract', 'step': 'romfs', 'frac': 0.5, 'done': 500, 'total': 1000, 'unit': 'B', 'rate_bps': 250000000, 'blocks': 12},\n"
            "  {'ev': 'stage_end', 'k': 1, 'name': 'Extract', 'ok': True, 'summary': 'extracted 1000 B'},\n"
            "  {'ev': 'stage', 'k': 2, 'n': 2, 'name': 'Shaders', 'step': 'compile'},\n"
            "  {'ev': 'progress', 'k': 2, 'name': 'Shaders', 'step': 'Complete', 'frac': 1.0, 'done': 100, 'total': 100, 'unit': 'shaders'},\n"
            "]\n"
            "for o in lines:\n"
            "  print(json.dumps(o), flush=True)\n"
        )
        stream_buf = io.StringIO()
        stream_rep = vct.Reporter(mode="json", stream=stream_buf)
        vct._run_json_streaming(
            [sys.executable, "-c", child_py],
            stream_rep,
            stage_k=3,
            stage_name="Seal playable cart",
            frac_range=(0.40, 0.90),
        )
        out_evs = [json.loads(line) for line in stream_buf.getvalue().splitlines()]
        prog_evs = [e for e in out_evs if e["ev"] == "progress"]
        fracs = [e["frac"] for e in prog_evs if e["frac"] is not None]
        self.assertEqual(fracs, sorted(fracs), f"expected monotonic fractions, got {fracs}")
        self.assertAlmostEqual(fracs[0], 0.40, places=3)
        self.assertAlmostEqual(fracs[1], 0.525, places=3)
        self.assertAlmostEqual(fracs[-1], 0.90, places=3)
        self.assertEqual(prog_evs[1]["done"], 500)
        self.assertEqual(prog_evs[1]["rate_bps"], 250000000)
        self.assertEqual(prog_evs[1]["blocks"], 12)
        self.assertNotIn("Complete", prog_evs[-1]["step"])
        self.assertIn("Verifying sealed N18C archive", prog_evs[-1]["step"])
        say_evs = [e for e in out_evs if e["ev"] == "say"]
        self.assertTrue(any("extracted 1000 B" in e["msg"] for e in say_evs))


if __name__ == "__main__":
    unittest.main()
