mod beam_link;
mod cli;
mod gui;
mod pipeline;
mod settings;

use clap::Parser;

#[cfg(windows)]
fn hide_console_if_launched_from_explorer() {
    unsafe {
        let mut pids = [0u32; 4];
        let count = windows_sys::Win32::System::Console::GetConsoleProcessList(
            pids.as_mut_ptr(),
            pids.len() as u32,
        );
        // When double-clicked in Explorer, this process is the sole owner of its console window.
        if count == 1 {
            windows_sys::Win32::System::Console::FreeConsole();
        }
    }
}

#[cfg(not(windows))]
fn hide_console_if_launched_from_explorer() {}

fn main() {
    if std::env::args_os().len() > 1 {
        let parsed = cli::Cli::parse();
        if let Some(cmd) = parsed.cmd {
            if let Err(err) = cli::run_command(cmd) {
                eprintln!("Error: {err:#}");
                std::process::exit(1);
            }
            return;
        }
    }

    hide_console_if_launched_from_explorer();
    if let Err(err) = gui::run_gui() {
        eprintln!("Error: {err:#}");
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::pipeline::{self, BuildJob, BuildMode, ExtraMediaSpec};
    use nx18_ios_core::nso_rewrite::test_helpers::build_nso0;
    use nx18_ios_core::nx_archive::test_helpers::{
        build_encrypted_nca3, build_pfs0, build_switch_romfs,
    };
    use nx18_ios_core::nx_format::{self, NxArchive, NX18_MAGIC, NX18_SEAL_TAG, NX_DATA_START};
    use std::fs;

    #[test]
    fn end_to_end_playable_and_data_only_and_enrich_produce_n18c_sealed_carts() {
        let dir = tempfile::Builder::new()
            .prefix("nx18_builder_e2e_")
            .tempdir()
            .unwrap();

        // Create a synthetic encrypted Switch NSP + prod.keys
        let header_key = [0x41u8; 32];
        let kak_app_00 = [0x42u8; 16];
        let ctr_key = [0x43u8; 16];
        let tid = 0x0100_ABCD_EF01_0000u64;
        let keys_path = dir.path().join("prod.keys");
        fs::write(
            &keys_path,
            format!(
                "header_key = {}\nkey_area_key_application_00 = {}\n",
                header_key.iter().map(|b| format!("{b:02x}")).collect::<String>(),
                kak_app_00.iter().map(|b| format!("{b:02x}")).collect::<String>(),
            ),
        )
        .unwrap();

        let text = vec![0xD5, 0x03, 0x20, 0x1F].repeat(0x400);
        let main_nso = build_nso0(&text, &vec![0u8; 0x1000], &vec![0u8; 0x1000], 0x1000, true);
        let exefs = build_pfs0(&[("main", &main_nso)]);
        let romfs_payload = b"NX18_BUILDER_WINDOWS_PAYLOAD_VERIFY_1234567890".repeat(512);
        let romfs = build_switch_romfs(&[("level1/map.bin", &romfs_payload)]);
        let prog_nca = build_encrypted_nca3(
            &header_key,
            &kak_app_00,
            &ctr_key,
            0,
            tid,
            Some(&exefs),
            Some(&romfs),
        );
        let nsp_path = dir.path().join("test_game.nsp");
        fs::write(&nsp_path, build_pfs0(&[("prog.nca", &prog_nca)])).unwrap();

        let art_path = dir.path().join("art.jpg");
        fs::write(&art_path, b"\xFF\xD8\xFF\xE0FAKE_ART").unwrap();
        let cheat_path = dir.path().join("godmode.txt");
        fs::write(&cheat_path, b"[Infinite HP]\n04000000 00001000 1F2003D5\n").unwrap();

        // 1. Scan
        let scanned = pipeline::scan_sources(&[nsp_path.clone()], Some(&keys_path)).unwrap();
        assert_eq!(scanned.len(), 1);
        assert_eq!(scanned[0].title_id, "0100ABCDEF010000");
        assert!(scanned[0].requires_keys);

        // 2. Single-pass Playable Code + Data build
        let playable_nx = dir.path().join("playable.nx");
        let rep = pipeline::build_virtual_cart(
            &BuildJob {
                base_path: nsp_path.clone(),
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                title_id: None,
                prod_keys_path: Some(keys_path.clone()),
                out_nx_path: playable_nx.clone(),
                mode: BuildMode::PlayableCodeAndData,
                compress_zstd: true,
                extras: ExtraMediaSpec {
                    art_path: Some(art_path.clone()),
                    logo_path: None,
                    icon_path: None,
                    manual_pdf_path: None,
                    cheat_files: vec![cheat_path.clone()],
                },
            },
            |_, _| {},
        )
        .unwrap();
        assert!(rep.is_nx18_sealed);
        assert_eq!(rep.patched_modules, vec!["main".to_string()]);
        assert!(rep.has_profile);

        // Verify N18C wire header & sealed payload on disk
        let disk_bytes = fs::read(&playable_nx).unwrap();
        assert_eq!(&disk_bytes[0..4], NX18_MAGIC);
        assert_eq!(&disk_bytes[228..236], NX18_SEAL_TAG);
        assert!(
            !disk_bytes[NX_DATA_START as usize..]
                .windows(4)
                .any(|w| w == b"NXCT" || w == b"NXMF"),
            "N18C payload must not leak plaintext NXCT/NXMF headers"
        );

        // Verify full inspect + CRC-32C + SHA-256 + embedded nx18/manifest.json (Apple-only!)
        let insp = pipeline::inspect_cart(&playable_nx, true).unwrap();
        assert!(insp.is_nx18_sealed);
        assert!(insp.verified_integrity);
        let man = insp.playable_payload.expect("playable manifest present");
        assert_eq!(man.schema, 1);
        assert_eq!(man.dmsh_chain, pipeline::DMSH_CHAIN);
        assert_eq!(man.media_files, vec!["art.jpg".to_string()]);
        assert_eq!(man.cheat_files, vec!["godmode.txt".to_string()]);
        let v0 = man.versions.get("v0").expect("v0 entry");
        assert!(v0.has_patched);
        assert!(v0.has_profile);
        assert!(!v0.has_mac_shaders);
        assert!(!v0.has_ios_shaders);

        let arc = NxArchive::open(&playable_nx).unwrap();
        assert!(arc.find_path(arc.extra_root, "nx18/versions/v0/patched/main.patched.bin").is_some());
        assert!(arc.find_path(arc.extra_root, "nx18/versions/v0/profile/profile.json").is_some());
        drop(arc);

        // 3. Data-Only build
        let data_nx = dir.path().join("data_only.nx");
        let rep2 = pipeline::build_virtual_cart(
            &BuildJob {
                base_path: nsp_path.clone(),
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                title_id: None,
                prod_keys_path: Some(keys_path.clone()),
                out_nx_path: data_nx.clone(),
                mode: BuildMode::DataOnly,
                compress_zstd: true,
                extras: ExtraMediaSpec::default(),
            },
            |_, _| {},
        )
        .unwrap();
        assert!(rep2.is_nx18_sealed);
        assert!(rep2.patched_modules.is_empty());
        let insp2 = pipeline::inspect_cart(&data_nx, true).unwrap();
        assert!(insp2.is_nx18_sealed);
        assert!(!insp2.has_extra_files);

        // 4. Enrich Data-Only cart with artwork -> generation 1, still N18C sealed
        let enr = pipeline::enrich_cart(
            &data_nx,
            &[],
            &[],
            Some(&keys_path),
            &ExtraMediaSpec {
                art_path: Some(art_path),
                ..Default::default()
            },
            true,
            |_, _| {},
        )
        .unwrap();
        assert_eq!(enr.generation, 1);
        let insp3 = nx_format::inspect_nx_archive_ex(&data_nx, true).unwrap();
        assert!(insp3.is_nx18_sealed);
        assert!(insp3.has_extra_files);
    }
}
