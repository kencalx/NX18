pub mod beam_client;
pub mod beam_server;
pub mod builder;
pub mod pcm_ring;
pub mod profile;
pub mod social;
pub mod stream_conn;
pub mod stream_proto;
pub mod stun;
pub mod tester_report;

#[cfg(test)]
mod tests {
    use super::beam_client::{SecureTunnelSession, TUNNEL_CLIENT_HELLO_LEN, TUNNEL_MAGIC};
    use super::builder::{self, BuildJob, BuildMode, ExtraMediaSpec};
    use super::profile::{clean_profile_name, Nx18Profile};
    use super::social::{
        build_friend_link, decrypt_e2ee, encrypt_e2ee, normalize_friend_code,
        parse_friend_link, SocialKeyBundle, SocialSignedEnvelope,
    };
    use super::stream_proto::{
        self, avcc_frame_to_annex_b, fec_xor_encode, ivf_frame_header, ivf_stream_header,
        FrameAssembler, ReplayWindow, VideoConfig, VideoFec, VideoFrag,
    };
    use base64::engine::general_purpose::STANDARD as B64;
    use base64::Engine;
    use chacha20poly1305::aead::{Aead, KeyInit};
    use chacha20poly1305::{ChaCha20Poly1305, Key, Nonce};
    use hkdf::Hkdf;
    use hmac::{Hmac, Mac};
    use nx18_ios_core::nso_rewrite::test_helpers::build_nso0;
    use nx18_ios_core::nx_archive::test_helpers::{
        build_encrypted_nca3, build_pfs0, build_switch_romfs,
    };
    use sha2::{Digest, Sha256};
    use std::fs;
    use std::io::{Read, Write};
    use std::net::{TcpListener, TcpStream};
    use std::thread;
    use x25519_dalek::{EphemeralSecret, PublicKey as X25519PublicKey};

    #[test]
    fn stream_proto_roundtrip_replay_fec_and_bitstream_helpers() {
        let key = [0x5Au8; 32];
        let wire = stream_proto::pack_packet(
            &key,
            stream_proto::DIR_H2C,
            stream_proto::PKT_PONG,
            0,
            7,
            &12345u32.to_le_bytes(),
        )
        .unwrap();
        let (hdr, plain) =
            stream_proto::unpack_packet(&key, stream_proto::DIR_H2C, &wire).unwrap();
        assert_eq!(hdr.pkt_type, stream_proto::PKT_PONG);
        assert_eq!(hdr.seq, 7);
        assert_eq!(stream_proto::decode_pong(&plain), Some(12345));
        assert!(stream_proto::unpack_packet(&key, stream_proto::DIR_C2H, &wire).is_none());

        let mut win = ReplayWindow::new();
        assert!(win.check(1));
        assert!(!win.check(1));
        assert!(win.check(5));
        assert!(win.check(3));
        assert!(!win.check(3));

        // XOR FEC recovery for a missing fragment
        let f0 = b"AAAABBBBCCCC";
        let f1 = b"111122223333";
        let f2 = b"XXXXYYYYZZZZ";
        let (parity, len_xor) = fec_xor_encode(&[f0.as_slice(), f1.as_slice(), f2.as_slice()]);
        let mut asm = FrameAssembler::new();
        let (r0, _) = asm.push_frag(VideoFrag {
            frame_id: 10,
            frag_idx: 0,
            frag_count: 3,
            pts_us: 100,
            is_keyframe: true,
            data: f0.to_vec(),
        });
        assert!(r0.is_empty());
        let (r1, _) = asm.push_frag(VideoFrag {
            frame_id: 10,
            frag_idx: 2,
            frag_count: 3,
            pts_us: 100,
            is_keyframe: true,
            data: f2.to_vec(),
        });
        assert!(r1.is_empty());
        let (r2, _) = asm.push_fec(VideoFec {
            frame_id: 10,
            group_start: 0,
            group_count: 3,
            len_xor,
            parity,
        });
        assert_eq!(r2.len(), 1);
        assert_eq!(r2[0].data, [f0.as_slice(), f1.as_slice(), f2.as_slice()].concat());
        assert_eq!(asm.fec_recovered, 1);

        // AVCC -> Annex-B & IVF headers
        let cfg = VideoConfig {
            codec: stream_proto::CODEC_H264,
            width: 1920,
            height: 1080,
            fps: 60,
            flags: 0,
            param_sets: vec![vec![0x67, 0x42], vec![0x68, 0xCE]],
        };
        let csd = cfg.to_annex_b_csd();
        assert_eq!(csd, vec![0, 0, 0, 1, 0x67, 0x42, 0, 0, 0, 1, 0x68, 0xCE]);
        let avcc = vec![0, 0, 0, 3, 0x65, 0x88, 0x84];
        let annex = avcc_frame_to_annex_b(&avcc, Some(&csd));
        assert!(annex.ends_with(&[0, 0, 0, 1, 0x65, 0x88, 0x84]));
        assert!(annex.starts_with(&[0, 0, 0, 1, 0x67, 0x42]));

        let ivf = ivf_stream_header(1920, 1080, 60);
        assert_eq!(&ivf[0..4], b"DKIF");
        assert_eq!(&ivf[8..12], b"AV01");
        let fh = ivf_frame_header(512, 42);
        assert_eq!(u32::from_le_bytes(fh[0..4].try_into().unwrap()), 512);
        assert_eq!(u64::from_le_bytes(fh[4..12].try_into().unwrap()), 42);
    }

    #[test]
    fn secure_tunnel_handshake_and_framing_roundtrip() {
        type HmacSha256 = Hmac<Sha256>;
        let secret = "deadbeefcafebabe0123456789abcdef";
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();

        let srv = thread::spawn(move || {
            let (mut s, _) = listener.accept().unwrap();
            let mut ch = [0u8; TUNNEL_CLIENT_HELLO_LEN];
            s.read_exact(&mut ch).unwrap();
            assert_eq!(&ch[..5], &TUNNEL_MAGIC);
            let c_pub: [u8; 32] = ch[5..37].try_into().unwrap();
            let psk: [u8; 32] = Sha256::digest(secret.as_bytes()).into();
            let s_priv = EphemeralSecret::random_from_rng(rand_core::OsRng);
            let s_pub = X25519PublicKey::from(&s_priv);
            let s_nonce = [0x22u8; 16];
            let mut h = Sha256::new();
            h.update(b"NX18-BEAM-REMOTE-V1");
            h.update(&ch);
            h.update(TUNNEL_MAGIC);
            h.update(s_pub.as_bytes());
            h.update(s_nonce);
            let transcript: [u8; 32] = h.finalize().into();
            let mut mac = <HmacSha256 as Mac>::new_from_slice(&psk).unwrap();
            mac.update(b"server-hello-v1");
            mac.update(&transcript);
            let s_mac = mac.finalize().into_bytes();
            let mut sh = Vec::new();
            sh.extend_from_slice(&TUNNEL_MAGIC);
            sh.extend_from_slice(s_pub.as_bytes());
            sh.extend_from_slice(&s_nonce);
            sh.extend_from_slice(&s_mac);
            s.write_all(&sh).unwrap();

            let shared = s_priv.diffie_hellman(&X25519PublicKey::from(c_pub));
            let mut salt = Vec::new();
            salt.extend_from_slice(&psk);
            salt.extend_from_slice(&transcript);
            let hk = Hkdf::<Sha256>::new(Some(&salt), shared.as_bytes());
            let mut c2s = [0u8; 32];
            let mut s2c = [0u8; 32];
            hk.expand(b"nx18-c2s", &mut c2s).unwrap();
            hk.expand(b"nx18-s2c", &mut s2c).unwrap();

            let mut len_b = [0u8; 4];
            s.read_exact(&mut len_b).unwrap();
            let plen = u32::from_be_bytes(len_b) as usize;
            let mut ct = vec![0u8; plen];
            s.read_exact(&mut ct).unwrap();
            let plain = ChaCha20Poly1305::new(Key::from_slice(&c2s))
                .decrypt(Nonce::from_slice(&[0u8; 12]), ct.as_slice())
                .unwrap();
            assert_eq!(plain, b"HELLO FROM RAY");

            let resp_ct = ChaCha20Poly1305::new(Key::from_slice(&s2c))
                .encrypt(Nonce::from_slice(&[0u8; 12]), b"PONG FROM MAC".as_slice())
                .unwrap();
            s.write_all(&(resp_ct.len() as u32).to_be_bytes()).unwrap();
            s.write_all(&resp_ct).unwrap();
        });

        let mut cli = TcpStream::connect(addr).unwrap();
        let mut sess = SecureTunnelSession::client_handshake_io(&mut cli, secret).unwrap();
        let f = sess.seal_frame(b"HELLO FROM RAY").unwrap();
        cli.write_all(&f).unwrap();
        let mut lb = [0u8; 4];
        cli.read_exact(&mut lb).unwrap();
        let mut ct = vec![0u8; u32::from_be_bytes(lb) as usize];
        cli.read_exact(&mut ct).unwrap();
        let plain = sess.open_frame(&ct).unwrap();
        assert_eq!(plain, b"PONG FROM MAC");
        srv.join().unwrap();
    }

    #[test]
    fn social_identity_link_signature_and_e2ee_roundtrip() {
        let b1 = SocialKeyBundle::generate();
        let b2 = SocialKeyBundle::generate();
        let id1 = b1.public_identity("Cody").unwrap();
        let id2 = b2.public_identity("Alex").unwrap();
        assert!(id1.friend_code.starts_with("NX-"));
        assert_eq!(id1.friend_code.len(), 17);
        assert_eq!(normalize_friend_code(&id1.friend_code.replace('-', "")), Some(id1.friend_code.clone()));

        let link = build_friend_link(&id1);
        let parsed = parse_friend_link(&link).unwrap();
        assert_eq!(parsed.friend_code, id1.friend_code);
        assert_eq!(parsed.display_name, "Cody");

        let msg_id = uuid::Uuid::new_v4().to_string().to_ascii_uppercase();
        let a1 = b1.agreement_secret().unwrap();
        let a2 = b2.agreement_secret().unwrap();
        let pub2: [u8; 32] = B64.decode(&id2.agreement_public_key_base64).unwrap().try_into().unwrap();
        let pub1: [u8; 32] = B64.decode(&id1.agreement_public_key_base64).unwrap().try_into().unwrap();
        let cipher = encrypt_e2ee(b"secret ray chat", &a1, &pub2, &msg_id).unwrap();
        let env = SocialSignedEnvelope::make_signed(
            msg_id.clone(),
            "encryptedMessage",
            &id1,
            &b1.signing_key().unwrap(),
            &id2.friend_code,
            Some(B64.encode(&cipher)),
            None,
        );
        assert!(env.verify_signature());
        let plain = decrypt_e2ee(&B64.decode(env.ciphertext_base64.unwrap()).unwrap(), &a2, &pub1, &msg_id).unwrap();
        assert_eq!(plain, b"secret ray chat");

        assert_eq!(clean_profile_name("Cody_18").unwrap(), "Cody_18");
        assert!(clean_profile_name("waytoolongnickname").is_err());
        let mut prof = Nx18Profile::default();
        prof.set_name("RayUser").unwrap();
        assert_eq!(prof.name, "RayUser");
        assert_eq!(prof.stamp_generation, 1);
    }

    #[test]
    fn builder_n18c_verify_and_fat32_split_join_roundtrip() {
        let dir = tempfile::Builder::new().prefix("nx18_ray_core_").tempdir().unwrap();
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
        let romfs_payload = b"NX18_RAY_CORE_PAYLOAD_CHECK_2026".repeat(256);
        let romfs = build_switch_romfs(&[("data/test.bin", &romfs_payload)]);
        let prog_nca = build_encrypted_nca3(&header_key, &kak_app_00, &ctr_key, 0, tid, Some(&exefs), Some(&romfs));
        let nsp_path = dir.path().join("game.nsp");
        fs::write(&nsp_path, build_pfs0(&[("prog.nca", &prog_nca)])).unwrap();

        let out_nx = dir.path().join("ray_game.nx");
        let rep = builder::build_virtual_cart(
            &BuildJob {
                base_path: nsp_path,
                update_paths: Vec::new(),
                dlc_paths: Vec::new(),
                title_id: None,
                program_index: None,
                prod_keys_path: Some(keys_path),
                out_nx_path: out_nx.clone(),
                mode: BuildMode::PlayableCodeAndData,
                compress_zstd: true,
                extras: ExtraMediaSpec::default(),
            },
            |_, _| {},
        )
        .unwrap();
        assert!(rep.is_nx18_sealed);

        let verify = builder::verify_nx_integrity(&out_nx).unwrap();
        assert!(verify.ok);

        // PSO seed extract (missing) -> embed -> extract -> dedup embed
        let pso_out = dir.path().join("extracted_pso.tsv");
        let (found0, rows0) = builder::extract_pso_seed_to_file(&out_nx, &pso_out).unwrap();
        assert!(!found0);
        assert_eq!(rows0, 0);

        let seed1 = dir.path().join("seed1.tsv");
        fs::write(&seed1, "# NX18 PSO seed\nS\t1111\t2222\nS\t3333\t4444\n").unwrap();
        let e1 = builder::embed_pso_seed_into_nx(&out_nx, &seed1).unwrap();
        assert_eq!(e1.pso_seed_rows, 2);
        assert_eq!(e1.pso_added_rows, 2);

        let seed2 = dir.path().join("seed2.tsv");
        fs::write(&seed2, "S\t3333\t4444\nS\t5555\t6666\n").unwrap();
        let e2 = builder::embed_pso_seed_into_nx(&out_nx, &seed2).unwrap();
        assert_eq!(e2.pso_seed_rows, 3);
        assert_eq!(e2.pso_added_rows, 1);

        let (found1, rows1) = builder::extract_pso_seed_to_file(&out_nx, &pso_out).unwrap();
        assert!(found1);
        assert_eq!(rows1, 3);
        let extracted = fs::read_to_string(&pso_out).unwrap();
        assert!(extracted.contains("S\t1111\t2222"));
        assert!(extracted.contains("S\t5555\t6666"));

        let verify_after = builder::verify_nx_integrity(&out_nx).unwrap();
        assert!(verify_after.ok);
        assert!(verify_after.is_nx18_sealed);

        let split_dir = dir.path().join("parts");
        let parts = builder::split_nx_for_fat32(&out_nx, &split_dir, 4096, |_, _| {}).unwrap();
        assert!(parts.len() >= 2);
        let joined = dir.path().join("joined.nx");
        builder::join_split_nx(&parts[0], &joined, |_, _| {}).unwrap();
        assert_eq!(fs::read(&out_nx).unwrap(), fs::read(&joined).unwrap());
    }

    #[test]
    fn gameshare_slot_key_derivation_and_join_leave_http() {
        let master = [0xA5u8; 32];
        assert_eq!(stream_proto::derive_slot_key(&master, 0), master);
        let k1 = stream_proto::derive_slot_key(&master, 1);
        let k2 = stream_proto::derive_slot_key(&master, 2);
        let k3 = stream_proto::derive_slot_key(&master, 3);
        assert_ne!(k1, master);
        assert_ne!(k1, k2);
        assert_ne!(k2, k3);
        assert_eq!(k1, stream_proto::derive_slot_key(&master, 1));

        // Double-check InputPacket player_idx encode matches dm_stream_proto.h offset 26.
        let inp = stream_proto::InputPacket {
            player_idx: 2,
            ..Default::default()
        };
        let enc = stream_proto::encode_input(&inp);
        assert_eq!(enc[26], 2);

        // Mock Mac Beam GameShare HTTP endpoints
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let srv = thread::spawn(move || {
            for idx in 0..2 {
                let (mut s, _) = listener.accept().unwrap();
                let _ = s.set_read_timeout(Some(std::time::Duration::from_secs(2)));
                let mut acc = Vec::new();
                let mut tmp = [0u8; 2048];
                let hdr_end = loop {
                    let n = s.read(&mut tmp).unwrap();
                    assert!(n > 0);
                    acc.extend_from_slice(&tmp[..n]);
                    if let Some(pos) = acc.windows(4).position(|w| w == b"\r\n\r\n") {
                        break pos + 4;
                    }
                };
                let head = String::from_utf8_lossy(&acc[..hdr_end]).to_string();
                let content_len: usize = head
                    .lines()
                    .find_map(|l| {
                        let (k, v) = l.split_once(':')?;
                        if k.trim().eq_ignore_ascii_case("content-length") {
                            v.trim().parse().ok()
                        } else {
                            None
                        }
                    })
                    .unwrap_or(0);
                while acc.len() < hdr_end + content_len {
                    let n = s.read(&mut tmp).unwrap();
                    if n == 0 {
                        break;
                    }
                    acc.extend_from_slice(&tmp[..n]);
                }
                let body_str = String::from_utf8_lossy(&acc[hdr_end..hdr_end + content_len]).to_string();
                let json: serde_json::Value = serde_json::from_str(&body_str).unwrap();
                if idx == 0 {
                    assert!(head.starts_with("POST /api/v1/stream/join "));
                    assert_eq!(json["join_code"], "AB12CD");
                    assert_eq!(json["device_name"], "RayTest");
                    let body = serde_json::json!({
                        "session_id": "sess-gs-1",
                        "title_id": "010015100B514000",
                        "title": "Test Party Game",
                        "udp_port": 49999,
                        "session_key_hex": "11".repeat(32),
                        "width": 1280,
                        "height": 720,
                        "fps": 60,
                        "bitrate_kbps": 6000,
                        "codec": "h264",
                        "hdr": false,
                        "protocol_version": 1,
                        "assigned_player": 2,
                        "join_code": "AB12CD",
                        "guest_count": 2
                    })
                    .to_string();
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    s.write_all(resp.as_bytes()).unwrap();
                } else {
                    assert!(head.starts_with("POST /api/v1/stream/leave "));
                    assert_eq!(json["join_code"], "AB12CD");
                    assert_eq!(json["assigned_player"], 2);
                    let body = "{\"ok\":true}";
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    s.write_all(resp.as_bytes()).unwrap();
                }
            }
        });

        let joined = super::beam_client::join_gameshare("127.0.0.1", port, "ab-12-cd", "RayTest").unwrap();
        assert_eq!(joined.assigned_player, Some(2));
        assert_eq!(joined.join_code.as_deref(), Some("AB12CD"));
        assert_eq!(joined.guest_count, Some(2));
        assert_eq!(joined.connect_host, "127.0.0.1");
        super::beam_client::leave_gameshare("127.0.0.1", port, "AB12CD", 2).unwrap();
        srv.join().unwrap();
    }
}
