mod beam_link;
mod cli;
mod gui;
mod pipeline;
mod settings;

use clap::Parser;

fn main() {
    let initial_files = if std::env::args_os().len() > 1 {
        let parsed = cli::Cli::parse();
        if let Some(cmd) = parsed.cmd {
            if let Err(err) = cli::run_command(cmd) {
                eprintln!("Error: {err:#}");
                std::process::exit(1);
            }
            return;
        }
        parsed.files
    } else {
        Vec::new()
    };

    if let Err(err) = gui::run_gui(initial_files) {
        eprintln!("Error: {err:#}");
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::beam_link;
    use super::pipeline::{self, BuildJob, BuildMode, ExtraMediaSpec};
    use nx18_ios_core::nso_rewrite::test_helpers::build_nso0;
    use nx18_ios_core::nx_archive::test_helpers::{
        build_encrypted_nca3, build_pfs0, build_switch_romfs,
    };
    use nx18_ios_core::nx_format::{self, NxArchive, NX18_MAGIC, NX18_SEAL_TAG, NX_DATA_START};
    use std::fs;
    use std::io::{Read, Write};
    use std::net::TcpStream;

    fn write_synthetic_nsp(dir: &std::path::Path) -> (std::path::PathBuf, std::path::PathBuf) {
        let header_key = [0x41u8; 32];
        let kak_app_00 = [0x42u8; 16];
        let ctr_key = [0x43u8; 16];
        let tid = 0x0100_ABCD_EF01_0000u64;
        let keys_path = dir.join("prod.keys");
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
        let romfs_payload = b"NX18_BUILDER_LINUX_PAYLOAD_VERIFY_1234567890".repeat(512);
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
        let nsp_path = dir.join("test_game.nsp");
        fs::write(&nsp_path, build_pfs0(&[("prog.nca", &prog_nca)])).unwrap();
        (nsp_path, keys_path)
    }

    fn http_request(port: u16, req: &str) -> (String, Vec<u8>) {
        let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
        stream.write_all(req.as_bytes()).unwrap();
        stream.flush().unwrap();
        let mut raw = Vec::new();
        stream.read_to_end(&mut raw).unwrap();
        let split = raw
            .windows(4)
            .position(|w| w == b"\r\n\r\n")
            .expect("HTTP header terminator");
        let head = String::from_utf8_lossy(&raw[..split]).into_owned();
        let body = raw[split + 4..].to_vec();
        (head, body)
    }

    #[test]
    fn end_to_end_playable_and_data_only_and_enrich_produce_n18c_sealed_carts() {
        let dir = tempfile::Builder::new()
            .prefix("nx18_builder_linux_e2e_")
            .tempdir()
            .unwrap();
        let (nsp_path, keys_path) = write_synthetic_nsp(dir.path());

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

    #[test]
    fn end_to_end_beam_link_serves_only_n18c_sealed_carts_with_range_support() {
        let dir = tempfile::Builder::new()
            .prefix("nx18_builder_linux_beam_")
            .tempdir()
            .unwrap();
        let (nsp_path, keys_path) = write_synthetic_nsp(dir.path());
        let carts_dir = dir.path().join("carts");
        fs::create_dir_all(&carts_dir).unwrap();

        let sealed_nx = carts_dir.join("sealed.nx");
        let rep = pipeline::build_virtual_cart(
            &BuildJob {
                base_path: nsp_path,
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                title_id: None,
                prod_keys_path: Some(keys_path),
                out_nx_path: sealed_nx.clone(),
                mode: BuildMode::DataOnly,
                compress_zstd: true,
                extras: ExtraMediaSpec::default(),
            },
            |_, _| {},
        )
        .unwrap();
        assert!(rep.is_nx18_sealed);

        // Place an unsealed fake `.nx` file alongside to ensure Beam Link filters it out.
        let fake_nx = carts_dir.join("unsealed.nx");
        fs::write(&fake_nx, b"NXAR_NOT_SEALED_FAKE_ARCHIVE_DATA").unwrap();

        let mut server = beam_link::start_server(carts_dir, 0).unwrap();
        let port = server.port;
        let code = server.pairing_code();
        assert_eq!(server.game_count(), 1);

        // Ping
        let (head, body) = http_request(port, "GET /api/v1/ping HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
        assert!(head.starts_with("HTTP/1.1 200 OK"), "ping head: {head}");
        let ping: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(ping["service"], "nx18-beam-link");

        // Pair
        let pair_body = serde_json::json!({ "code": code, "device_name": "LinuxTest" }).to_string();
        let pair_req = format!(
            "POST /api/v1/pair HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{pair_body}",
            pair_body.len()
        );
        let (head, body) = http_request(port, &pair_req);
        assert!(head.starts_with("HTTP/1.1 200 OK"), "pair head: {head}");
        let pair_json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        let token = pair_json["token"].as_str().unwrap();

        // Games catalog contains ONLY the sealed N18C cart
        let games_req = format!(
            "GET /api/v1/games HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nConnection: close\r\n\r\n"
        );
        let (head, body) = http_request(port, &games_req);
        assert!(head.starts_with("HTTP/1.1 200 OK"), "games head: {head}");
        let games_json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        let games = games_json["games"].as_array().unwrap();
        assert_eq!(games.len(), 1);
        assert_eq!(games[0]["title_id"], "0100ABCDEF010000");

        // Range GET returns 206 Partial Content matching exact first 64 bytes on disk
        let range_req = format!(
            "GET /api/v1/games/0100ABCDEF010000/nx HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nRange: bytes=0-63\r\nConnection: close\r\n\r\n"
        );
        let (head, body) = http_request(port, &range_req);
        assert!(head.starts_with("HTTP/1.1 206 Partial Content"), "range head: {head}");
        let disk_head = fs::read(&sealed_nx).unwrap();
        assert_eq!(body.len(), 64);
        assert_eq!(&body[0..4], NX18_MAGIC);
        assert_eq!(&body[..], &disk_head[..64]);

        server.stop();
    }
}
