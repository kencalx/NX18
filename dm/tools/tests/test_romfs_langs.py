"""Tests for dm/tools/romfs_langs.py: sibling-bucket language asset classification, resolution, and voice-pack DLC filtering."""
from pathlib import Path
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/tools'))
import romfs_image   # noqa: E402
import romfs_langs as rl   # noqa: E402


class RomfsLangsTest(unittest.TestCase):
    def test_resolve_languages_all_subset_near_and_import_fallback(self):
        avail = ['en-GB', 'ja', 'fr', 'de']
        self.assertIsNone(rl.resolve_languages(None, avail))
        self.assertIsNone(rl.resolve_languages('', avail))
        self.assertIsNone(rl.resolve_languages('all', avail))
        self.assertIsNone(rl.resolve_languages('ALL', avail))
        self.assertEqual(rl.resolve_languages('en-US,ja', avail), ['en-GB', 'ja'])
        self.assertEqual(rl.resolve_languages(['Japanese', 'English'], avail), ['ja', 'en-GB'])
        self.assertIsNone(rl.resolve_languages('en-GB,ja,fr,de', avail))
        self.assertIsNone(rl.resolve_languages('en-US', ['ja']))
        self.assertIsNone(rl.resolve_languages('en-US', []))
        with self.assertRaises(ValueError):
            rl.resolve_languages('klingon', avail)

    def test_sibling_bucket_families_nintendo_wwise_creation_forge_iso_and_movies(self):
        supported = ['en-US', 'ja', 'fr', 'de']
        entries = [
            # Nintendo sead/agl Voice tree
            ('Voice/Resource/USen/hero.bars', 500_000),
            ('Voice/Resource/JPja/hero.bars', 600_000),
            ('Voice/Resource/EUfr/hero.bars', 450_000),
            # Wwise .pck banks & locale dirs
            ('Sound/Banks/English(US).pck', 2_000_000),
            ('Sound/Banks/Japanese.pck', 2_500_000),
            ('Sound/Banks/French(France).pck', 1_800_000),
            ('Audio/Wwise/en_US/dialog.wem', 100_000),
            ('Audio/Wwise/ja_JP/dialog.wem', 110_000),
            ('Audio/Wwise/de_DE/dialog.wem', 120_000),
            # Creation Engine BA2 voice archives
            ('Data/Fallout4 - Voices_en.ba2', 5_000_000),
            ('Data/Fallout4 - Voices_ja.ba2', 5_200_000),
            ('Data/Fallout4 - Voices_fr.ba2', 4_900_000),
            # Ubisoft Anvil .forge locale packs
            ('DataOunce_fr.forge', 3_000_000),
            ('DataOunce_de.forge', 3_100_000),
            # ISO-639-2/3 FMOD/UE3 voice banks
            ('BioGame/CookedSwitch/vo.eng_fsb', 800_000),
            ('BioGame/CookedSwitch/vo.jpn_fsb', 850_000),
            ('BioGame/CookedSwitch/vo.fra_fsb', 790_000),
            ('BioGame/CookedSwitch/vo.deu_fsb', 810_000),
            # Localized movies (folder and stem)
            ('Movie/en_US/intro.webm', 4_000_000),
            ('Movie/ja_JP/intro.webm', 4_100_000),
            ('Movie/fr_FR/intro.webm', 3_900_000),
            ('Movies/ending_en.bk2', 1_500_000),
            ('Movies/ending_ja.bk2', 1_600_000),
            ('Movies/ending_de.bk2', 1_400_000),
            # Unrelated core game files (must stay untouched)
            ('Data/common.pak', 9_000_000),
            ('Sound/Banks/Init.bnk', 120_000),
        ]
        classified = rl.classify_entries(entries, supported)
        self.assertEqual(classified['Voice/Resource/USen/hero.bars'], frozenset({'en-US'}))
        self.assertEqual(classified['Voice/Resource/JPja/hero.bars'], frozenset({'ja'}))
        self.assertEqual(classified['Voice/Resource/EUfr/hero.bars'], frozenset({'fr'}))
        self.assertEqual(classified['Sound/Banks/English(US).pck'], frozenset({'en-US'}))
        self.assertEqual(classified['Sound/Banks/French(France).pck'], frozenset({'fr'}))
        self.assertEqual(classified['Audio/Wwise/de_DE/dialog.wem'], frozenset({'de'}))
        self.assertEqual(classified['Data/Fallout4 - Voices_fr.ba2'], frozenset({'fr'}))
        self.assertEqual(classified['DataOunce_de.forge'], frozenset({'de'}))
        self.assertEqual(classified['BioGame/CookedSwitch/vo.fra_fsb'], frozenset({'fr'}))
        self.assertEqual(classified['Movie/fr_FR/intro.webm'], frozenset({'fr'}))
        self.assertEqual(classified['Movies/ending_de.bk2'], frozenset({'de'}))
        self.assertNotIn('Data/common.pak', classified)
        self.assertNotIn('Sound/Banks/Init.bnk', classified)

        dropped = rl.drop_paths_for(classified, ['en-US', 'ja'])
        self.assertEqual(dropped, {
            'Voice/Resource/EUfr/hero.bars',
            'Sound/Banks/French(France).pck',
            'Audio/Wwise/de_DE/dialog.wem',
            'Data/Fallout4 - Voices_fr.ba2',
            'DataOunce_fr.forge',
            'DataOunce_de.forge',
            'BioGame/CookedSwitch/vo.fra_fsb',
            'BioGame/CookedSwitch/vo.deu_fsb',
            'Movie/fr_FR/intro.webm',
            'Movies/ending_de.bk2',
        })

    def test_singletons_substrings_shaders_and_text_tables_protected(self):
        supported = ['en-US', 'ja', 'fr', 'de']
        entries = [
            ('Audio/EnglishHorn/horn.wav', 100_000),
            ('Movie/Deja_Vu.webm', 2_000_000),
            ('Data/Fallout4 - Shaders.ba2', 10_000_000),
            ('Shader/fr_lighting.bnsh', 500_000),
            ('Shader/de_lighting.bnsh', 500_000),
            ('Mals/USen.Product.sarc.zs', 200_000),
            ('Mals/JPja.Product.sarc.zs', 200_000),
            ('Font/en.bfarc', 400_000),
            ('Font/ja.bfarc', 400_000),
            ('System/Resource/ResourceSizeTable.100.rsizetable.zs', 100_000),
            ('Voice/Resource/USen/tiny.bars', 512),
            ('Voice/Resource/JPja/tiny.bars', 512),
            ('Data/Voices_en.ba2', 500_000),
            ('Data/Voices_ja.ba2', 500_000),
            ('Data/Shaders/Voice_en.pck', 500_000),
            ('Data/Shaders/Voice_ja.pck', 500_000),
        ]
        classified = rl.classify_entries(
            entries,
            supported,
            protected_paths={'Data/Voices_en.ba2'},
            shader_prefixes=('Data/Shaders/',),
        )
        # Because Data/Voices_en.ba2 is protected, Data/Voices_ja.ba2 loses its sibling and stays protected too.
        self.assertEqual(classified, {})

    def test_shared_regional_bucket_kept_when_one_twin_selected(self):
        supported = ['en-US', 'en-GB', 'ja']
        entries = [
            ('Sound/English.pck', 2_000_000),
            ('Sound/Japanese.pck', 3_000_000),
        ]
        classified = rl.classify_entries(entries, supported)
        self.assertEqual(classified['Sound/English.pck'], frozenset({'en-US', 'en-GB'}))
        self.assertEqual(classified['Sound/Japanese.pck'], frozenset({'ja'}))
        self.assertEqual(rl.drop_paths_for(classified, ['en-US']), {'Sound/Japanese.pck'})
        self.assertEqual(rl.drop_paths_for(classified, ['en-GB']), {'Sound/Japanese.pck'})
        self.assertEqual(rl.drop_paths_for(classified, ['ja']), {'Sound/English.pck'})
        summary = rl.language_bytes_summary(entries, classified, supported)
        self.assertEqual(summary, {'en-US': 2_000_000, 'ja': 3_000_000})
        self.assertEqual(sum(summary.values()), 5_000_000)

    def test_lang_trim_off_and_validation(self):
        supported = ['en-US', 'ja']
        entries = [
            ('Voice/Resource/USen/a.bars', 50_000),
            ('Voice/Resource/JPja/a.bars', 50_000),
        ]
        self.assertEqual(rl.classify_entries(entries, supported, lang_trim='off'), {})
        with self.assertRaises(ValueError):
            rl.classify_entries(entries, supported, lang_trim='bogus')

    def test_classify_dlc_images_voice_packs_vs_mixed_content(self):
        supported = ['en-US', 'ja', 'fr']
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            def make_img(name: str, files: dict[str, bytes]) -> Path:
                src = root / f'src_{name}'
                for rel, data in files.items():
                    p = src / rel
                    p.parent.mkdir(parents=True, exist_ok=True)
                    p.write_bytes(data)
                out = root / f'{name}.img'
                ents = romfs_image.entries(str(src))
                part = romfs_image.write(ents, str(out), romfs_image.copy_file)
                Path(part).rename(out)
                return out

            img_ja = make_img('0', {'Sound/Japanese/voice_01.wem': b'J' * 8192, 'Sound/Japanese/marker': b'ok'})
            img_fr = make_img('1', {'Sound/French/voice_01.wem': b'F' * 8192})
            img_mixed = make_img('2', {'Sound/French/voice_02.wem': b'F' * 8192, 'Data/quest.bin': b'Q' * 8192})

            res = rl.classify_dlc_images([img_ja, img_fr, img_mixed], supported)
            self.assertEqual(res, {img_ja: frozenset({'ja'}), img_fr: frozenset({'fr'})})

    def test_empty_and_root_shader_prefix_does_not_disable_trimming(self):
        supported = ['en-US', 'ja']
        entries = [
            ('Sound/English.pck', 20_000),
            ('Sound/Japanese.pck', 20_000),
            ('Shader/fr_lighting.bnsh', 20_000),
        ]
        classified = rl.classify_entries(entries, supported, shader_prefixes=['/', ''])
        self.assertEqual(set(classified.keys()), {'Sound/English.pck', 'Sound/Japanese.pck'})

    def test_resolve_languages_spaced_official_names(self):
        avail = ['en-US', 'en-GB', 'ja', 'es-419', 'pt-BR', 'zh-Hant']
        self.assertEqual(rl.resolve_languages('American English, Japanese', avail), ['en-US', 'ja'])
        self.assertEqual(rl.resolve_languages('Latin American Spanish; Brazilian Portuguese', avail), ['es-419', 'pt-BR'])
        self.assertEqual(rl.resolve_languages('Traditional Chinese', avail), ['zh-Hant'])
        self.assertEqual(rl.resolve_languages('en-US ja', avail), ['en-US', 'ja'])

    def test_shared_language_bytes_breakdown_for_mixed_regional_twins(self):
        supported = ['en-US', 'en-GB', 'ja']
        entries = [
            ('Sound/English.pck', 2_000_000),
            ('Voice/Resource/USen/only_us.bars', 500_000),
            ('Voice/Resource/EUen/only_gb.bars', 1_000_000),
            ('Sound/Japanese.pck', 3_000_000),
        ]
        classified = rl.classify_entries(entries, supported)
        summary = rl.language_bytes_summary(entries, classified, supported)
        shared = rl.language_shared_bytes(entries, classified)
        self.assertEqual(summary, {'en-US': 2_500_000, 'en-GB': 1_000_000, 'ja': 3_000_000})
        self.assertEqual(shared, {'en-GB|en-US': 2_000_000})

    def test_classify_dlc_images_standalone_voice_pack_and_multi_template(self):
        supported = ['en-US', 'ja', 'fr']
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            def make_img(name: str, files: dict[str, bytes]) -> Path:
                src = root / f'src_{name}'
                for rel, data in files.items():
                    p = src / rel
                    p.parent.mkdir(parents=True, exist_ok=True)
                    p.write_bytes(data)
                out = root / f'{name}.img'
                ents = romfs_image.entries(str(src))
                part = romfs_image.write(ents, str(out), romfs_image.copy_file)
                Path(part).rename(out)
                return out

            # Single standalone Japanese voice pack DLC (explicit Voice/ dir + specific JPja token)
            img_solo_ja = make_img('solo_ja', {'Voice/JPja/dialog.wem': b'J' * 8192})
            self.assertEqual(rl.classify_dlc_images([img_solo_ja], supported), {img_solo_ja: frozenset({'ja'})})

            # Single non-voice music DLC should NOT be classified standalone
            img_solo_music = make_img('solo_music', {'Music/en_theme.wav': b'M' * 8192})
            self.assertEqual(rl.classify_dlc_images([img_solo_music], supported), {})

            # Multi-template DLCs require full template signature match (not just first sorted template)
            img_multi_ja = make_img('m_ja', {'Audio/ja/a.wem': b'J' * 8192, 'Movie/ja/b.webm': b'J' * 8192})
            img_multi_fr = make_img('m_fr', {'Audio/fr/a.wem': b'F' * 8192, 'Movie/fr/b.webm': b'F' * 8192})
            self.assertEqual(
                rl.classify_dlc_images([img_multi_ja, img_multi_fr], supported),
                {img_multi_ja: frozenset({'ja'}), img_multi_fr: frozenset({'fr'})},
            )


if __name__ == '__main__':
    unittest.main()
