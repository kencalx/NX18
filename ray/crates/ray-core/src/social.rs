//! NX18 Social identity, Friend Codes (`NX-XXXX-XXXX-XXXX`), Ed25519 signing,
//! X25519 + HKDF-SHA256 + ChaCha20-Poly1305 E2EE chat, `nx18beam://friend` links,
//! Cloudflare Worker Relay client, and LAN TCP P2P transport.
//! Matches `beam/Sources/Model/SocialModels.swift` and
//! `tools/nx18-social-relay/src/worker.ts` byte-for-byte.

use anyhow::{anyhow, bail, Context, Result};
use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine;
use chacha20poly1305::aead::{Aead, KeyInit};
use chacha20poly1305::{ChaCha20Poly1305, Key, Nonce};
use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use hkdf::Hkdf;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream, ToSocketAddrs};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use uuid::Uuid;
use x25519_dalek::{PublicKey as X25519PublicKey, StaticSecret as X25519Secret};

pub const DEFAULT_RELAY_URL: &str = "https://nx18-social-relay.nx18-beam.workers.dev";
const HKDF_SALT: &[u8] = b"NX18-SOCIAL-E2EE-V1";
const MAX_MESSAGE_LEN: usize = 500;
const MAX_MESSAGES_PER_CONV: usize = 200;
const MAX_SEEN_ENVELOPES: usize = 2048;
const MAX_P2P_FRAME_BYTES: usize = 256 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SocialKeyBundle {
    #[serde(rename = "signingPrivateKeyBase64")]
    pub signing_private_key_base64: String,
    #[serde(rename = "agreementPrivateKeyBase64")]
    pub agreement_private_key_base64: String,
    #[serde(rename = "createdAt")]
    pub created_at: String,
}

impl SocialKeyBundle {
    pub fn generate() -> Self {
        let mut s_bytes = [0u8; 32];
        let mut a_bytes = [0u8; 32];
        getrandom::getrandom(&mut s_bytes).expect("CSPRNG");
        getrandom::getrandom(&mut a_bytes).expect("CSPRNG");
        let now = now_iso8601();
        Self {
            signing_private_key_base64: B64.encode(s_bytes),
            agreement_private_key_base64: B64.encode(a_bytes),
            created_at: now,
        }
    }

    pub fn signing_key(&self) -> Result<SigningKey> {
        let raw = B64
            .decode(&self.signing_private_key_base64)
            .context("decode signing key")?;
        let arr: [u8; 32] = raw
            .try_into()
            .map_err(|_| anyhow!("signing key must be 32 bytes"))?;
        Ok(SigningKey::from_bytes(&arr))
    }

    pub fn agreement_secret(&self) -> Result<X25519Secret> {
        let raw = B64
            .decode(&self.agreement_private_key_base64)
            .context("decode agreement key")?;
        let arr: [u8; 32] = raw
            .try_into()
            .map_err(|_| anyhow!("agreement key must be 32 bytes"))?;
        Ok(X25519Secret::from(arr))
    }

    pub fn public_identity(&self, display_name: &str) -> Result<SocialIdentity> {
        let s_pub = self.signing_key()?.verifying_key().to_bytes();
        let a_pub = X25519PublicKey::from(&self.agreement_secret()?).to_bytes();
        let code = derive_friend_code(&s_pub);
        Ok(SocialIdentity {
            friend_code: code,
            display_name: if display_name.trim().is_empty() {
                "Player".to_string()
            } else {
                display_name.trim().chars().take(24).collect()
            },
            signing_public_key_base64: B64.encode(s_pub),
            agreement_public_key_base64: B64.encode(a_pub),
            created_at: self.created_at.clone(),
        })
    }

    pub fn save(&self, data_dir: &Path) -> Result<()> {
        fs::create_dir_all(data_dir)?;
        let p = data_dir.join("social_identity.json");
        let tmp = data_dir.join(".social_identity.json.tmp");
        let data = serde_json::to_vec_pretty(self)?;
        fs::write(&tmp, data)?;
        fs::rename(&tmp, &p)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&p, fs::Permissions::from_mode(0o600));
        }
        Ok(())
    }

    pub fn load_or_create(data_dir: &Path) -> Self {
        let p = data_dir.join("social_identity.json");
        if let Ok(s) = fs::read_to_string(&p) {
            if let Ok(b) = serde_json::from_str::<Self>(&s) {
                if b.signing_key().is_ok() && b.agreement_secret().is_ok() {
                    return b;
                }
            }
        }
        let fresh = Self::generate();
        let _ = fresh.save(data_dir);
        fresh
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SocialIdentity {
    #[serde(rename = "friendCode")]
    pub friend_code: String,
    #[serde(rename = "displayName")]
    pub display_name: String,
    #[serde(rename = "signingPublicKeyBase64")]
    pub signing_public_key_base64: String,
    #[serde(rename = "agreementPublicKeyBase64")]
    pub agreement_public_key_base64: String,
    #[serde(rename = "createdAt")]
    pub created_at: String,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum FriendState {
    PendingIncoming,
    PendingOutgoing,
    Accepted,
    Blocked,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub enum FriendPresence {
    #[default]
    Offline,
    Online,
    InGame,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum SocialTransportKind {
    CloudKit,
    P2p,
    Relay,
    Local,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SocialPlayActivity {
    #[serde(rename = "titleID")]
    pub title_id: String,
    #[serde(rename = "gameName")]
    pub game_name: String,
    #[serde(rename = "totalMinutes")]
    pub total_minutes: i64,
    #[serde(rename = "lastPlayed")]
    pub last_played: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct FriendRecord {
    #[serde(rename = "friendCode")]
    pub friend_code: String,
    #[serde(rename = "displayName")]
    pub display_name: String,
    #[serde(rename = "signingPublicKeyBase64")]
    pub signing_public_key_base64: String,
    #[serde(rename = "agreementPublicKeyBase64")]
    pub agreement_public_key_base64: String,
    pub state: FriendState,
    pub presence: FriendPresence,
    #[serde(rename = "currentTitleID", default, skip_serializing_if = "Option::is_none")]
    pub current_title_id: Option<String>,
    #[serde(rename = "currentGameName", default, skip_serializing_if = "Option::is_none")]
    pub current_game_name: Option<String>,
    #[serde(rename = "lastSeen", default, skip_serializing_if = "Option::is_none")]
    pub last_seen: Option<String>,
    #[serde(rename = "lastHostHint", default, skip_serializing_if = "Option::is_none")]
    pub last_host_hint: Option<String>,
    #[serde(rename = "lastPortHint", default, skip_serializing_if = "Option::is_none")]
    pub last_port_hint: Option<u16>,
    #[serde(rename = "unreadCount", default)]
    pub unread_count: u32,
    #[serde(rename = "addedAt")]
    pub added_at: String,
    #[serde(rename = "updatedAt")]
    pub updated_at: String,
    #[serde(rename = "playActivity", default, skip_serializing_if = "Option::is_none")]
    pub play_activity: Option<Vec<SocialPlayActivity>>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum SocialMessageKind {
    Text,
    GameInvite,
    VoiceSignal,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SocialMessage {
    pub id: String,
    #[serde(rename = "conversationID")]
    pub conversation_id: String,
    #[serde(rename = "senderCode")]
    pub sender_code: String,
    #[serde(rename = "recipientCode")]
    pub recipient_code: String,
    pub kind: SocialMessageKind,
    pub body: String,
    #[serde(rename = "inviteURL", default, skip_serializing_if = "Option::is_none")]
    pub invite_url: Option<String>,
    #[serde(rename = "titleID", default, skip_serializing_if = "Option::is_none")]
    pub title_id: Option<String>,
    #[serde(rename = "gameName", default, skip_serializing_if = "Option::is_none")]
    pub game_name: Option<String>,
    #[serde(rename = "createdAt")]
    pub created_at: String,
    #[serde(rename = "deliveredVia")]
    pub delivered_via: SocialTransportKind,
    #[serde(rename = "isRead")]
    pub is_read: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SocialWirePayload {
    pub kind: String,
    #[serde(rename = "messageID", default, skip_serializing_if = "Option::is_none")]
    pub message_id: Option<String>,
    #[serde(rename = "senderCode")]
    pub sender_code: String,
    #[serde(rename = "senderName")]
    pub sender_name: String,
    #[serde(rename = "senderSigningPubKey")]
    pub sender_signing_pub_key: String,
    #[serde(rename = "senderAgreementPubKey")]
    pub sender_agreement_pub_key: String,
    #[serde(rename = "messageKind", default, skip_serializing_if = "Option::is_none")]
    pub message_kind: Option<SocialMessageKind>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub body: Option<String>,
    #[serde(rename = "inviteURL", default, skip_serializing_if = "Option::is_none")]
    pub invite_url: Option<String>,
    #[serde(rename = "titleID", default, skip_serializing_if = "Option::is_none")]
    pub title_id: Option<String>,
    #[serde(rename = "gameName", default, skip_serializing_if = "Option::is_none")]
    pub game_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub presence: Option<FriendPresence>,
    #[serde(rename = "playActivity", default, skip_serializing_if = "Option::is_none")]
    pub play_activity: Option<Vec<SocialPlayActivity>>,
    pub timestamp: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SocialSignedEnvelope {
    #[serde(default = "default_env_version")]
    pub version: i32,
    pub id: String,
    #[serde(rename = "envelopeType")]
    pub envelope_type: String,
    #[serde(rename = "senderCode")]
    pub sender_code: String,
    #[serde(rename = "recipientCode")]
    pub recipient_code: String,
    #[serde(rename = "senderSigningPubKey")]
    pub sender_signing_pub_key: String,
    #[serde(rename = "senderAgreementPubKey")]
    pub sender_agreement_pub_key: String,
    #[serde(rename = "senderName")]
    pub sender_name: String,
    pub timestamp: f64,
    #[serde(rename = "ciphertextBase64", default, skip_serializing_if = "Option::is_none")]
    pub ciphertext_base64: Option<String>,
    #[serde(rename = "plainPayloadBase64", default, skip_serializing_if = "Option::is_none")]
    pub plain_payload_base64: Option<String>,
    #[serde(rename = "signatureBase64")]
    pub signature_base64: String,
}

fn default_env_version() -> i32 {
    1
}

impl SocialSignedEnvelope {
    pub fn canonical_signing_data(&self) -> Vec<u8> {
        let clamped_ts: i64 = if self.timestamp.is_finite() {
            self.timestamp
                .round()
                .clamp(-62_135_596_800.0, 253_402_300_799.0) as i64
        } else {
            0
        };
        let s = [
            format!("v{}", self.version),
            self.id.to_ascii_uppercase(),
            self.envelope_type.clone(),
            self.sender_code.clone(),
            self.recipient_code.clone(),
            self.sender_signing_pub_key.clone(),
            self.sender_agreement_pub_key.clone(),
            self.sender_name.clone(),
            clamped_ts.to_string(),
            self.ciphertext_base64.clone().unwrap_or_default(),
            self.plain_payload_base64.clone().unwrap_or_default(),
        ]
        .join("\n");
        s.into_bytes()
    }

    pub fn make_signed(
        id_upper: String,
        envelope_type: &str,
        identity: &SocialIdentity,
        signing_key: &SigningKey,
        recipient_code: &str,
        ciphertext_base64: Option<String>,
        plain_payload_base64: Option<String>,
    ) -> Self {
        let ts = now_epoch_f64();
        let mut env = Self {
            version: 1,
            id: id_upper.to_ascii_uppercase(),
            envelope_type: envelope_type.to_string(),
            sender_code: identity.friend_code.clone(),
            recipient_code: recipient_code.to_ascii_uppercase(),
            sender_signing_pub_key: identity.signing_public_key_base64.clone(),
            sender_agreement_pub_key: identity.agreement_public_key_base64.clone(),
            sender_name: identity.display_name.clone(),
            timestamp: ts,
            ciphertext_base64,
            plain_payload_base64,
            signature_base64: String::new(),
        };
        let sig = signing_key.sign(&env.canonical_signing_data());
        env.signature_base64 = B64.encode(sig.to_bytes());
        env
    }

    pub fn verify_signature(&self) -> bool {
        if !self.timestamp.is_finite()
            || self.timestamp < -62_135_596_800.0
            || self.timestamp > 253_402_300_799.0
        {
            return false;
        }
        let Ok(pub_bytes) = B64.decode(&self.sender_signing_pub_key) else {
            return false;
        };
        let Ok(pub_arr): Result<[u8; 32], _> = pub_bytes.try_into() else {
            return false;
        };
        let Ok(sig_bytes) = B64.decode(&self.signature_base64) else {
            return false;
        };
        let Ok(sig_arr): Result<[u8; 64], _> = sig_bytes.try_into() else {
            return false;
        };
        if derive_friend_code(&pub_arr) != self.sender_code.to_ascii_uppercase() {
            return false;
        }
        let Ok(vk) = VerifyingKey::from_bytes(&pub_arr) else {
            return false;
        };
        let sig = Signature::from_bytes(&sig_arr);
        vk.verify(&self.canonical_signing_data(), &sig).is_ok()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SocialPublicProfile {
    #[serde(rename = "friendCode")]
    pub friend_code: String,
    #[serde(rename = "displayName")]
    pub display_name: String,
    #[serde(rename = "signingPublicKeyBase64")]
    pub signing_public_key_base64: String,
    #[serde(rename = "agreementPublicKeyBase64")]
    pub agreement_public_key_base64: String,
    pub presence: FriendPresence,
    #[serde(rename = "currentTitleID", default, skip_serializing_if = "Option::is_none")]
    pub current_title_id: Option<String>,
    #[serde(rename = "currentGameName", default, skip_serializing_if = "Option::is_none")]
    pub current_game_name: Option<String>,
    #[serde(rename = "lastSeen")]
    pub last_seen: f64,
    #[serde(rename = "playActivity", default, skip_serializing_if = "Option::is_none")]
    pub play_activity: Option<Vec<SocialPlayActivity>>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq)]
pub struct SocialStateSnapshot {
    #[serde(default)]
    pub friends: Vec<FriendRecord>,
    #[serde(default)]
    pub messages: Vec<SocialMessage>,
    #[serde(rename = "updatedAt", default = "epoch_iso8601")]
    pub updated_at: String,
    #[serde(rename = "lastInboxSinceMs", default, skip_serializing_if = "Option::is_none")]
    pub last_inbox_since_ms: Option<i64>,
    #[serde(rename = "seenEnvelopeIDs", default)]
    pub seen_envelope_ids: Vec<String>,
}

fn epoch_iso8601() -> String {
    "1970-01-01T00:00:00Z".to_string()
}

impl SocialStateSnapshot {
    pub fn store_path(data_dir: &Path) -> PathBuf {
        data_dir.join("social_state.json")
    }

    pub fn load(data_dir: &Path) -> Self {
        let p = Self::store_path(data_dir);
        fs::read_to_string(&p)
            .ok()
            .and_then(|s| serde_json::from_str::<Self>(&s).ok())
            .unwrap_or_default()
    }

    pub fn save(&self, data_dir: &Path) -> Result<()> {
        fs::create_dir_all(data_dir)?;
        let p = Self::store_path(data_dir);
        let tmp = data_dir.join(".social_state.json.tmp");
        let data = serde_json::to_vec_pretty(self)?;
        fs::write(&tmp, data)?;
        fs::rename(&tmp, &p)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&p, fs::Permissions::from_mode(0o600));
        }
        Ok(())
    }

    pub fn merge(local: &Self, remote: &Self) -> Self {
        let mut fmap: HashMap<String, FriendRecord> = HashMap::new();
        for f in &local.friends {
            fmap.insert(f.friend_code.to_ascii_uppercase(), f.clone());
        }
        for r in &remote.friends {
            let key = r.friend_code.to_ascii_uppercase();
            if let Some(ex) = fmap.get(&key).cloned() {
                let mut winner = if r.updated_at > ex.updated_at {
                    r.clone()
                } else {
                    ex.clone()
                };
                if (ex.state == FriendState::Blocked && r.state != FriendState::Blocked && ex.updated_at >= r.updated_at)
                    || (r.state == FriendState::Blocked && ex.state != FriendState::Blocked && r.updated_at >= ex.updated_at)
                {
                    winner.state = FriendState::Blocked;
                }
                if winner.display_name.is_empty() {
                    winner.display_name = ex.display_name;
                }
                if winner.signing_public_key_base64.is_empty() {
                    winner.signing_public_key_base64 = ex.signing_public_key_base64;
                }
                if winner.agreement_public_key_base64.is_empty() {
                    winner.agreement_public_key_base64 = ex.agreement_public_key_base64;
                }
                if winner.play_activity.is_none() {
                    winner.play_activity = ex.play_activity;
                }
                fmap.insert(key, winner);
            } else {
                fmap.insert(key, r.clone());
            }
        }
        let mut friends: Vec<FriendRecord> = fmap.into_values().collect();
        friends.sort_by(|a, b| a.friend_code.cmp(&b.friend_code));

        let mut mmap: HashMap<String, SocialMessage> = HashMap::new();
        for m in &local.messages {
            mmap.insert(m.id.to_ascii_uppercase(), m.clone());
        }
        for m in &remote.messages {
            let k = m.id.to_ascii_uppercase();
            if let Some(ex) = mmap.get_mut(&k) {
                ex.is_read = ex.is_read || m.is_read;
            } else {
                mmap.insert(k, m.clone());
            }
        }
        let messages = trim_messages(mmap.into_values().collect());

        let mut seen = Vec::new();
        let mut seen_set = HashSet::new();
        for id in local.seen_envelope_ids.iter().chain(remote.seen_envelope_ids.iter()) {
            let up = id.to_ascii_uppercase();
            if seen_set.insert(up.clone()) {
                seen.push(up);
            }
        }
        if seen.len() > MAX_SEEN_ENVELOPES {
            let drop_n = seen.len() - MAX_SEEN_ENVELOPES;
            seen.drain(..drop_n);
        }

        let updated_at = if local.updated_at >= remote.updated_at {
            local.updated_at.clone()
        } else {
            remote.updated_at.clone()
        };
        let cursor = local
            .last_inbox_since_ms
            .unwrap_or(0)
            .max(remote.last_inbox_since_ms.unwrap_or(0));

        Self {
            friends,
            messages,
            updated_at,
            last_inbox_since_ms: if cursor > 0 { Some(cursor) } else { None },
            seen_envelope_ids: seen,
        }
    }

    pub fn record_seen(&mut self, id: &str) {
        let up = id.to_ascii_uppercase();
        if !self.seen_envelope_ids.iter().any(|x| x == &up) {
            self.seen_envelope_ids.push(up);
            if self.seen_envelope_ids.len() > MAX_SEEN_ENVELOPES {
                let drop_n = self.seen_envelope_ids.len() - MAX_SEEN_ENVELOPES;
                self.seen_envelope_ids.drain(..drop_n);
            }
        }
    }
}

fn trim_messages(msgs: Vec<SocialMessage>) -> Vec<SocialMessage> {
    let mut grouped: HashMap<String, Vec<SocialMessage>> = HashMap::new();
    for m in msgs {
        grouped.entry(m.conversation_id.to_ascii_uppercase()).or_default().push(m);
    }
    let mut out = Vec::new();
    for (_, mut list) in grouped {
        list.sort_by(|a, b| a.created_at.cmp(&b.created_at));
        if list.len() > MAX_MESSAGES_PER_CONV {
            let drop_n = list.len() - MAX_MESSAGES_PER_CONV;
            list.drain(..drop_n);
        }
        out.extend(list);
    }
    out.sort_by(|a, b| a.created_at.cmp(&b.created_at));
    out
}

pub fn derive_friend_code(signing_pub: &[u8; 32]) -> String {
    let digest = Sha256::digest(signing_pub);
    let mut arr = [0u8; 8];
    arr.copy_from_slice(&digest[..8]);
    let v = u64::from_be_bytes(arr) % 1_000_000_000_000;
    let d = format!("{v:012}");
    format!("NX-{}-{}-{}", &d[0..4], &d[4..8], &d[8..12])
}

pub fn normalize_friend_code(raw: &str) -> Option<String> {
    let trimmed = raw.trim().to_ascii_uppercase();
    if trimmed.starts_with("NX-") && trimmed.len() == 17 {
        let parts: Vec<&str> = trimmed.split('-').collect();
        if parts.len() == 4
            && parts[0] == "NX"
            && parts[1..].iter().all(|p| p.len() == 4 && p.bytes().all(|b| b.is_ascii_digit()))
        {
            return Some(trimmed);
        }
    }
    if trimmed
        .bytes()
        .all(|b| b.is_ascii_digit() || matches!(b, b'-' | b' ' | b'N' | b'X'))
    {
        let digits: String = trimmed.chars().filter(|c| c.is_ascii_digit()).collect();
        if digits.len() == 12 {
            return Some(format!(
                "NX-{}-{}-{}",
                &digits[0..4],
                &digits[4..8],
                &digits[8..12]
            ));
        }
    }
    None
}

pub fn encrypt_e2ee(
    plaintext: &[u8],
    sender_secret: &X25519Secret,
    recipient_pub_bytes: &[u8; 32],
    context: &str,
) -> Result<Vec<u8>> {
    let peer_pub = X25519PublicKey::from(*recipient_pub_bytes);
    let shared = sender_secret.diffie_hellman(&peer_pub);
    let hk = Hkdf::<Sha256>::new(Some(HKDF_SALT), shared.as_bytes());
    let mut sym = [0u8; 32];
    hk.expand(context.as_bytes(), &mut sym)
        .map_err(|_| anyhow!("HKDF expand failed"))?;
    let cipher = ChaCha20Poly1305::new(Key::from_slice(&sym));
    let mut nonce_bytes = [0u8; 12];
    getrandom::getrandom(&mut nonce_bytes).map_err(|_| anyhow!("CSPRNG failed"))?;
    let ct = cipher
        .encrypt(Nonce::from_slice(&nonce_bytes), plaintext)
        .map_err(|_| anyhow!("E2EE encrypt failed"))?;
    let mut out = Vec::with_capacity(12 + ct.len());
    out.extend_from_slice(&nonce_bytes);
    out.extend_from_slice(&ct);
    Ok(out)
}

pub fn decrypt_e2ee(
    combined: &[u8],
    recipient_secret: &X25519Secret,
    sender_pub_bytes: &[u8; 32],
    context: &str,
) -> Result<Vec<u8>> {
    if combined.len() < 12 + 16 {
        bail!("Ciphertext too short");
    }
    let peer_pub = X25519PublicKey::from(*sender_pub_bytes);
    let shared = recipient_secret.diffie_hellman(&peer_pub);
    let hk = Hkdf::<Sha256>::new(Some(HKDF_SALT), shared.as_bytes());
    let mut sym = [0u8; 32];
    hk.expand(context.as_bytes(), &mut sym)
        .map_err(|_| anyhow!("HKDF expand failed"))?;
    let cipher = ChaCha20Poly1305::new(Key::from_slice(&sym));
    cipher
        .decrypt(Nonce::from_slice(&combined[..12]), &combined[12..])
        .map_err(|_| anyhow!("E2EE decrypt failed"))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedFriendLink {
    pub friend_code: String,
    pub display_name: String,
    pub signing_public_key_base64: String,
    pub agreement_public_key_base64: String,
}

pub fn build_friend_link(identity: &SocialIdentity) -> String {
    format!(
        "nx18beam://friend?code={}&name={}&pk={}&ek={}",
        percent_encode(&identity.friend_code),
        percent_encode(&identity.display_name),
        percent_encode(&identity.signing_public_key_base64),
        percent_encode(&identity.agreement_public_key_base64),
    )
}

pub fn parse_friend_link(raw: &str) -> Option<ParsedFriendLink> {
    let s = raw.trim();
    let rest = s
        .strip_prefix("nx18beam://friend?")
        .or_else(|| s.strip_prefix("NX18BEAM://friend?"))?;
    let mut map: HashMap<String, String> = HashMap::new();
    for pair in rest.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            map.insert(k.to_ascii_lowercase(), percent_decode(v));
        }
    }
    let code = normalize_friend_code(map.get("code")?)?;
    let pk = map.get("pk")?.clone();
    let ek = map.get("ek")?.clone();
    let pk_raw: [u8; 32] = B64.decode(&pk).ok()?.try_into().ok()?;
    let ek_raw = B64.decode(&ek).ok()?;
    if ek_raw.len() != 32 || derive_friend_code(&pk_raw) != code {
        return None;
    }
    let name = map
        .get("name")
        .map(|n| n.trim().chars().take(24).collect::<String>())
        .filter(|n| !n.is_empty())
        .unwrap_or_else(|| "Player".to_string());
    Some(ParsedFriendLink {
        friend_code: code,
        display_name: name,
        signing_public_key_base64: pk,
        agreement_public_key_base64: ek,
    })
}

fn percent_encode(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for b in input.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(hex) = std::str::from_utf8(&bytes[i + 1..i + 3]) {
                if let Ok(v) = u8::from_str_radix(hex, 16) {
                    out.push(v);
                    i += 3;
                    continue;
                }
            }
        } else if bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

pub fn now_epoch_f64() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

pub fn now_iso8601() -> String {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    unix_to_iso8601(secs)
}

fn unix_to_iso8601(secs: u64) -> String {
    let days = secs / 86_400;
    let sod = secs % 86_400;
    let hh = sod / 3600;
    let mm = (sod % 3600) / 60;
    let ss = sod % 60;
    // Howard Hinnant civil-from-days algorithm
    let z = days as i64 + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let yr = if m <= 2 { y + 1 } else { y };
    format!("{yr:04}-{m:02}-{d:02}T{hh:02}:{mm:02}:{ss:02}Z")
}

fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for b in digest {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

pub fn normalize_relay_url(raw: &str) -> Option<String> {
    let s = raw.trim().trim_end_matches('/');
    if s.starts_with("https://") || s.starts_with("http://") {
        Some(s.to_string())
    } else {
        None
    }
}

const MAX_ACK_BATCH: usize = 20;
const MAX_INBOX_PAGES: usize = 16;

fn percent_encode_query_value(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn signed_relay_request_with_query(
    method: &str,
    base_url: &str,
    sign_path: &str,
    query: Option<&str>,
    body: &[u8],
    identity: &SocialIdentity,
    signing_key: &SigningKey,
) -> ureq::Request {
    let ts = now_epoch_f64() as i64;
    let canonical = format!(
        "{}\n{}\n{}\n{}",
        method.to_ascii_uppercase(),
        sign_path,
        ts,
        sha256_hex(body)
    );
    let sig = signing_key.sign(canonical.as_bytes());
    let url = match query {
        Some(q) if !q.is_empty() => format!("{}{}?{q}", base_url.trim_end_matches('/'), sign_path),
        _ => format!("{}{}", base_url.trim_end_matches('/'), sign_path),
    };
    let req = match method {
        "POST" => ureq::post(&url).set("Content-Type", "application/json"),
        _ => ureq::get(&url),
    };
    req.timeout(Duration::from_secs(10))
        .set("X-NX18-Code", &identity.friend_code)
        .set("X-NX18-Key", &identity.signing_public_key_base64)
        .set("X-NX18-Timestamp", &ts.to_string())
        .set("X-NX18-Sig", &B64.encode(sig.to_bytes()))
}

fn signed_relay_request(
    method: &str,
    base_url: &str,
    path: &str,
    body: &[u8],
    identity: &SocialIdentity,
    signing_key: &SigningKey,
) -> ureq::Request {
    signed_relay_request_with_query(method, base_url, path, None, body, identity, signing_key)
}

pub fn relay_publish_profile(
    base_url: &str,
    profile: &SocialPublicProfile,
    identity: &SocialIdentity,
    signing_key: &SigningKey,
) -> Result<()> {
    let body = serde_json::to_vec(profile)?;
    let _ = signed_relay_request("POST", base_url, "/v1/profile", &body, identity, signing_key)
        .send_bytes(&body)
        .context("relay publish profile")?;
    Ok(())
}

pub fn relay_lookup_profile(base_url: &str, code: &str) -> Result<Option<SocialPublicProfile>> {
    let norm = normalize_friend_code(code).ok_or_else(|| anyhow!("Invalid friend code"))?;
    let url = format!("{}/v1/profile/{norm}", base_url.trim_end_matches('/'));
    match ureq::get(&url).timeout(Duration::from_secs(8)).call() {
        Ok(resp) => Ok(Some(resp.into_json()?)),
        Err(ureq::Error::Status(404, _)) => Ok(None),
        Err(e) => Err(anyhow!("relay lookup failed: {e}")),
    }
}

pub fn relay_send_envelope(
    base_url: &str,
    env: &SocialSignedEnvelope,
    identity: &SocialIdentity,
    signing_key: &SigningKey,
) -> Result<()> {
    let body = serde_json::to_vec(env)?;
    let _ = signed_relay_request("POST", base_url, "/v1/send", &body, identity, signing_key)
        .send_bytes(&body)
        .context("relay send envelope")?;
    Ok(())
}

pub fn relay_poll_inbox(
    base_url: &str,
    identity: &SocialIdentity,
    signing_key: &SigningKey,
) -> Result<Vec<SocialSignedEnvelope>> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct InboxResp {
        envelopes: Vec<SocialSignedEnvelope>,
        #[serde(default)]
        has_more: bool,
        #[serde(default)]
        next_cursor: Option<String>,
    }

    let path = format!("/v1/inbox/{}", identity.friend_code.to_ascii_uppercase());
    let mut all_envelopes = Vec::new();
    let mut seen_ids = std::collections::HashSet::new();
    let mut seen_cursors = std::collections::HashSet::new();
    let mut cursor: Option<String> = None;

    for _ in 0..MAX_INBOX_PAGES {
        let query = cursor
            .as_deref()
            .map(|c| format!("cursor={}", percent_encode_query_value(c)));
        let resp = signed_relay_request_with_query(
            "GET",
            base_url,
            &path,
            query.as_deref(),
            &[],
            identity,
            signing_key,
        )
        .call()
        .context("relay poll inbox")?;
        let parsed: InboxResp = resp.into_json()?;
        for env in parsed.envelopes {
            if seen_ids.insert(env.id.clone()) {
                all_envelopes.push(env);
            }
        }
        if !parsed.has_more {
            break;
        }
        let Some(next) = parsed.next_cursor.filter(|c| !c.trim().is_empty()) else {
            break;
        };
        if !seen_cursors.insert(next.clone()) {
            break;
        }
        cursor = Some(next);
    }

    Ok(all_envelopes)
}

pub fn relay_ack(
    base_url: &str,
    ids: &[String],
    identity: &SocialIdentity,
    signing_key: &SigningKey,
) -> Result<()> {
    if ids.is_empty() {
        return Ok(());
    }
    #[derive(Serialize)]
    struct AckBody<'a> {
        code: &'a str,
        ids: &'a [String],
    }
    for chunk in ids.chunks(MAX_ACK_BATCH) {
        let body = serde_json::to_vec(&AckBody {
            code: &identity.friend_code,
            ids: chunk,
        })?;
        let _ = signed_relay_request("POST", base_url, "/v1/ack", &body, identity, signing_key)
            .send_bytes(&body)
            .context("relay ack")?;
    }
    Ok(())
}

pub fn send_p2p_envelope(host: &str, port: u16, env: &SocialSignedEnvelope) -> Result<()> {
    let payload = serde_json::to_vec(env)?;
    if payload.len() > MAX_P2P_FRAME_BYTES {
        bail!("P2P envelope exceeds limit");
    }
    let addr = format!("{host}:{port}")
        .to_socket_addrs()?
        .next()
        .ok_or_else(|| anyhow!("Unresolvable P2P peer"))?;
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_secs(2))?;
    let _ = stream.set_write_timeout(Some(Duration::from_secs(3)));
    let mut frame = Vec::with_capacity(4 + payload.len());
    frame.extend_from_slice(&(payload.len() as u32).to_be_bytes());
    frame.extend_from_slice(&payload);
    stream.write_all(&frame)?;
    Ok(())
}

pub struct P2pSocialListener {
    pub port: u16,
    stop: Arc<AtomicBool>,
}

impl P2pSocialListener {
    pub fn start(
        on_envelope: impl Fn(SocialSignedEnvelope, Option<String>, Option<u16>) + Send + Sync + 'static,
    ) -> Result<Self> {
        let listener = TcpListener::bind("0.0.0.0:0")?;
        let port = listener.local_addr()?.port();
        listener.set_nonblocking(true)?;
        let stop = Arc::new(AtomicBool::new(false));
        let stop_c = Arc::clone(&stop);
        let cb = Arc::new(on_envelope);
        thread::Builder::new()
            .name("nx18-ray-social-p2p".to_string())
            .spawn(move || {
                while !stop_c.load(Ordering::Relaxed) {
                    match listener.accept() {
                        Ok((mut stream, peer_addr)) => {
                            let cb = Arc::clone(&cb);
                            thread::spawn(move || {
                                let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
                                let mut len_buf = [0u8; 4];
                                if stream.read_exact(&mut len_buf).is_err() {
                                    return;
                                }
                                let len = u32::from_be_bytes(len_buf) as usize;
                                if len == 0 || len > MAX_P2P_FRAME_BYTES {
                                    return;
                                }
                                let mut buf = vec![0u8; len];
                                if stream.read_exact(&mut buf).is_err() {
                                    return;
                                }
                                if let Ok(env) = serde_json::from_slice::<SocialSignedEnvelope>(&buf) {
                                    cb(env, Some(peer_addr.ip().to_string()), None);
                                }
                            });
                        }
                        Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                            thread::sleep(Duration::from_millis(50));
                        }
                        Err(_) => break,
                    }
                }
            })?;
        Ok(Self { port, stop })
    }
}

impl Drop for P2pSocialListener {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
    }
}

/// High-level helper orchestrating local identity, friend list mutations, E2EE chat, and relay sync.
#[derive(Clone)]
pub struct SocialService {
    pub data_dir: PathBuf,
    pub key_bundle: SocialKeyBundle,
    pub state: SocialStateSnapshot,
    pub relay_url: String,
    pub presence: FriendPresence,
    pub active_title_id: Option<String>,
    pub active_game_name: Option<String>,
}

impl SocialService {
    pub fn load(data_dir: &Path, relay_url: Option<&str>) -> Self {
        let key_bundle = SocialKeyBundle::load_or_create(data_dir);
        let state = SocialStateSnapshot::load(data_dir);
        Self {
            data_dir: data_dir.to_path_buf(),
            key_bundle,
            state,
            relay_url: relay_url
                .and_then(normalize_relay_url)
                .unwrap_or_else(|| DEFAULT_RELAY_URL.to_string()),
            presence: FriendPresence::Online,
            active_title_id: None,
            active_game_name: None,
        }
    }

    pub fn identity(&self, display_name: &str) -> Result<SocialIdentity> {
        self.key_bundle.public_identity(display_name)
    }

    pub fn save(&self) -> Result<()> {
        self.key_bundle.save(&self.data_dir)?;
        self.state.save(&self.data_dir)?;
        Ok(())
    }

    pub fn apply_mac_sync(
        &mut self,
        bundle: SocialKeyBundle,
        remote_state: &SocialStateSnapshot,
        relay_url: Option<&str>,
    ) -> Result<()> {
        let _ = bundle.signing_key()?;
        let _ = bundle.agreement_secret()?;
        self.key_bundle = bundle;
        self.state = SocialStateSnapshot::merge(&self.state, remote_state);
        if let Some(u) = relay_url.and_then(normalize_relay_url) {
            self.relay_url = u;
        }
        self.save()
    }

    pub fn reset_standalone_identity(&mut self, display_name: &str) -> Result<SocialIdentity> {
        self.key_bundle = SocialKeyBundle::generate();
        self.key_bundle.save(&self.data_dir)?;
        self.state = SocialStateSnapshot::default();
        self.state.save(&self.data_dir)?;
        self.key_bundle.public_identity(display_name)
    }

    pub fn refresh_from_relay(&mut self, display_name: &str) -> Result<String> {
        let id = self.identity(display_name)?;
        let s_key = self.key_bundle.signing_key()?;
        let prof = SocialPublicProfile {
            friend_code: id.friend_code.clone(),
            display_name: id.display_name.clone(),
            signing_public_key_base64: id.signing_public_key_base64.clone(),
            agreement_public_key_base64: id.agreement_public_key_base64.clone(),
            presence: self.presence,
            current_title_id: self.active_title_id.clone(),
            current_game_name: self.active_game_name.clone(),
            last_seen: now_epoch_f64(),
            play_activity: None,
        };
        let _ = relay_publish_profile(&self.relay_url, &prof, &id, &s_key);
        let envs = relay_poll_inbox(&self.relay_url, &id, &s_key)?;
        let mut ack_ids = Vec::new();
        for env in envs {
            if self.handle_incoming(display_name, &env, SocialTransportKind::Relay, None, None) {
                ack_ids.push(env.id);
            }
        }
        if !ack_ids.is_empty() {
            let _ = relay_ack(&self.relay_url, &ack_ids, &id, &s_key);
        }
        let accepted_codes: Vec<String> = self
            .state
            .friends
            .iter()
            .filter(|f| f.state == FriendState::Accepted)
            .map(|f| f.friend_code.clone())
            .collect();
        for code in accepted_codes {
            if let Ok(Some(p)) = relay_lookup_profile(&self.relay_url, &code) {
                self.update_friend_presence(&p);
            }
        }
        self.state.updated_at = now_iso8601();
        self.save()?;
        Ok(format!("Synced with relay ({} friends)", self.state.friends.len()))
    }

    pub fn add_friend(&mut self, display_name: &str, code_or_link: &str) -> Result<FriendRecord> {
        let id = self.identity(display_name)?;
        let s_key = self.key_bundle.signing_key()?;
        let now = now_iso8601();
        let rec = if let Some(parsed) = parse_friend_link(code_or_link) {
            if parsed.friend_code == id.friend_code {
                bail!("That is your own Friend Code.");
            }
            FriendRecord {
                friend_code: parsed.friend_code,
                display_name: parsed.display_name,
                signing_public_key_base64: parsed.signing_public_key_base64,
                agreement_public_key_base64: parsed.agreement_public_key_base64,
                state: FriendState::PendingOutgoing,
                presence: FriendPresence::Offline,
                current_title_id: None,
                current_game_name: None,
                last_seen: None,
                last_host_hint: None,
                last_port_hint: None,
                unread_count: 0,
                added_at: now.clone(),
                updated_at: now,
                play_activity: None,
            }
        } else {
            let code = normalize_friend_code(code_or_link)
                .ok_or_else(|| anyhow!("Enter a valid Friend Code (NX-XXXX-XXXX-XXXX) or nx18beam://friend link."))?;
            if code == id.friend_code {
                bail!("That is your own Friend Code.");
            }
            let prof = relay_lookup_profile(&self.relay_url, &code).ok().flatten();
            FriendRecord {
                friend_code: code.clone(),
                display_name: prof
                    .as_ref()
                    .map(|p| p.display_name.clone())
                    .unwrap_or_else(|| format!("Friend {}", &code[code.len() - 4..])),
                signing_public_key_base64: prof
                    .as_ref()
                    .map(|p| p.signing_public_key_base64.clone())
                    .unwrap_or_default(),
                agreement_public_key_base64: prof
                    .as_ref()
                    .map(|p| p.agreement_public_key_base64.clone())
                    .unwrap_or_default(),
                state: FriendState::PendingOutgoing,
                presence: prof.as_ref().map(|p| p.presence).unwrap_or(FriendPresence::Offline),
                current_title_id: prof.as_ref().and_then(|p| p.current_title_id.clone()),
                current_game_name: prof.as_ref().and_then(|p| p.current_game_name.clone()),
                last_seen: prof.as_ref().map(|p| unix_to_iso8601(p.last_seen.max(0.0) as u64)),
                last_host_hint: None,
                last_port_hint: None,
                unread_count: 0,
                added_at: now.clone(),
                updated_at: now,
                play_activity: prof.and_then(|p| p.play_activity),
            }
        };
        let target = rec.friend_code.clone();
        self.upsert_friend(rec.clone());
        let wire = SocialWirePayload {
            kind: "request".to_string(),
            message_id: None,
            sender_code: id.friend_code.clone(),
            sender_name: id.display_name.clone(),
            sender_signing_pub_key: id.signing_public_key_base64.clone(),
            sender_agreement_pub_key: id.agreement_public_key_base64.clone(),
            message_kind: None,
            body: None,
            invite_url: None,
            title_id: self.active_title_id.clone(),
            game_name: self.active_game_name.clone(),
            presence: Some(self.presence),
            play_activity: None,
            timestamp: now_epoch_f64(),
        };
        let env = SocialSignedEnvelope::make_signed(
            Uuid::new_v4().to_string().to_ascii_uppercase(),
            "request",
            &id,
            &s_key,
            &target,
            None,
            Some(B64.encode(serde_json::to_vec(&wire)?)),
        );
        let relay_res = relay_send_envelope(&self.relay_url, &env, &id, &s_key);
        self.save()?;
        if let Err(e) = relay_res {
            bail!("Could not send friend request via relay: {e:#}");
        }
        Ok(rec)
    }

    pub fn accept_friend(&mut self, display_name: &str, code: &str) -> Result<()> {
        let upper = code.to_ascii_uppercase();
        let id = self.identity(display_name)?;
        let s_key = self.key_bundle.signing_key()?;
        let Some(idx) = self.state.friends.iter().position(|f| f.friend_code.to_ascii_uppercase() == upper) else {
            bail!("Friend request not found");
        };
        self.state.friends[idx].state = FriendState::Accepted;
        self.state.friends[idx].updated_at = now_iso8601();
        let wire = SocialWirePayload {
            kind: "accept".to_string(),
            message_id: None,
            sender_code: id.friend_code.clone(),
            sender_name: id.display_name.clone(),
            sender_signing_pub_key: id.signing_public_key_base64.clone(),
            sender_agreement_pub_key: id.agreement_public_key_base64.clone(),
            message_kind: None,
            body: None,
            invite_url: None,
            title_id: self.active_title_id.clone(),
            game_name: self.active_game_name.clone(),
            presence: Some(self.presence),
            play_activity: None,
            timestamp: now_epoch_f64(),
        };
        let env = SocialSignedEnvelope::make_signed(
            Uuid::new_v4().to_string().to_ascii_uppercase(),
            "accept",
            &id,
            &s_key,
            &upper,
            None,
            Some(B64.encode(serde_json::to_vec(&wire)?)),
        );
        let relay_res = relay_send_envelope(&self.relay_url, &env, &id, &s_key);
        self.save()?;
        if let Err(e) = relay_res {
            bail!("Could not deliver friend acceptance via relay: {e:#}");
        }
        Ok(())
    }

    pub fn remove_friend(&mut self, code: &str) -> Result<()> {
        let upper = code.to_ascii_uppercase();
        self.state.friends.retain(|f| f.friend_code.to_ascii_uppercase() != upper);
        self.state.messages.retain(|m| m.conversation_id.to_ascii_uppercase() != upper);
        self.state.updated_at = now_iso8601();
        self.save()
    }

    pub fn send_text_message(&mut self, display_name: &str, friend_code: &str, text: &str) -> Result<SocialMessage> {
        let upper = friend_code.to_ascii_uppercase();
        let cleaned: String = text.trim().chars().take(MAX_MESSAGE_LEN).collect();
        if cleaned.is_empty() {
            bail!("Message is empty.");
        }
        let id = self.identity(display_name)?;
        let s_key = self.key_bundle.signing_key()?;
        let a_key = self.key_bundle.agreement_secret()?;
        let friend = self
            .state
            .friends
            .iter()
            .find(|f| f.friend_code.to_ascii_uppercase() == upper && f.state == FriendState::Accepted)
            .cloned()
            .ok_or_else(|| anyhow!("Friend is not accepted."))?;
        let peer_ek: [u8; 32] = B64
            .decode(&friend.agreement_public_key_base64)?
            .try_into()
            .map_err(|_| anyhow!("Missing encryption key for friend."))?;

        let msg_id = Uuid::new_v4().to_string().to_ascii_uppercase();
        let wire = SocialWirePayload {
            kind: "message".to_string(),
            message_id: Some(msg_id.clone()),
            sender_code: id.friend_code.clone(),
            sender_name: id.display_name.clone(),
            sender_signing_pub_key: id.signing_public_key_base64.clone(),
            sender_agreement_pub_key: id.agreement_public_key_base64.clone(),
            message_kind: Some(SocialMessageKind::Text),
            body: Some(cleaned.clone()),
            invite_url: None,
            title_id: None,
            game_name: None,
            presence: Some(self.presence),
            play_activity: None,
            timestamp: now_epoch_f64(),
        };
        let plain = serde_json::to_vec(&wire)?;
        let cipher = encrypt_e2ee(&plain, &a_key, &peer_ek, &msg_id)?;
        let env = SocialSignedEnvelope::make_signed(
            msg_id.clone(),
            "encryptedMessage",
            &id,
            &s_key,
            &upper,
            Some(B64.encode(&cipher)),
            None,
        );
        let mut via = SocialTransportKind::Local;
        let mut p2p_err: Option<anyhow::Error> = None;
        if let (Some(h), Some(p)) = (&friend.last_host_hint, friend.last_port_hint) {
            match send_p2p_envelope(h, p, &env) {
                Ok(()) => via = SocialTransportKind::P2p,
                Err(e) => p2p_err = Some(e),
            }
        }
        let relay_res = relay_send_envelope(&self.relay_url, &env, &id, &s_key);
        match relay_res {
            Ok(()) if via == SocialTransportKind::Local => via = SocialTransportKind::Relay,
            Ok(()) => {}
            Err(re) if via == SocialTransportKind::Local => {
                if let Some(pe) = p2p_err {
                    bail!("Failed to deliver message (P2P: {pe:#}; Relay: {re:#})");
                }
                bail!("Failed to deliver message via relay: {re:#}");
            }
            Err(_) => {}
        }
        self.state.record_seen(&msg_id);
        let msg = SocialMessage {
            id: msg_id,
            conversation_id: upper,
            sender_code: id.friend_code,
            recipient_code: friend.friend_code,
            kind: SocialMessageKind::Text,
            body: cleaned,
            invite_url: None,
            title_id: None,
            game_name: None,
            created_at: now_iso8601(),
            delivered_via: via,
            is_read: true,
        };
        self.state.messages.push(msg.clone());
        self.state.messages = trim_messages(std::mem::take(&mut self.state.messages));
        self.state.updated_at = now_iso8601();
        self.save()?;
        Ok(msg)
    }

    pub fn handle_incoming(
        &mut self,
        display_name: &str,
        env: &SocialSignedEnvelope,
        via: SocialTransportKind,
        host_hint: Option<String>,
        port_hint: Option<u16>,
    ) -> bool {
        let Ok(id) = self.identity(display_name) else {
            return true;
        };
        if env.recipient_code.to_ascii_uppercase() != id.friend_code
            || env.sender_code.to_ascii_uppercase() == id.friend_code
            || self.state.seen_envelope_ids.iter().any(|x| x.eq_ignore_ascii_case(&env.id))
            || !env.verify_signature()
        {
            return true;
        }
        let sender = env.sender_code.to_ascii_uppercase();
        if self
            .state
            .friends
            .iter()
            .any(|f| f.friend_code.to_ascii_uppercase() == sender && f.state == FriendState::Blocked)
        {
            return true;
        }
        let now = now_iso8601();
        match env.envelope_type.as_str() {
            "request" => {
                self.state.record_seen(&env.id);
                let existing = self.state.friends.iter().find(|f| f.friend_code.to_ascii_uppercase() == sender).cloned();
                if existing.as_ref().map(|f| f.state) == Some(FriendState::Accepted) {
                    return true;
                }
                let new_state = if existing.as_ref().map(|f| f.state) == Some(FriendState::PendingOutgoing) {
                    FriendState::Accepted
                } else {
                    FriendState::PendingIncoming
                };
                self.upsert_friend(FriendRecord {
                    friend_code: sender,
                    display_name: env.sender_name.clone(),
                    signing_public_key_base64: env.sender_signing_pub_key.clone(),
                    agreement_public_key_base64: env.sender_agreement_pub_key.clone(),
                    state: new_state,
                    presence: FriendPresence::Online,
                    current_title_id: None,
                    current_game_name: None,
                    last_seen: Some(now.clone()),
                    last_host_hint: host_hint.or_else(|| existing.as_ref().and_then(|e| e.last_host_hint.clone())),
                    last_port_hint: port_hint.or_else(|| existing.as_ref().and_then(|e| e.last_port_hint)),
                    unread_count: 0,
                    added_at: existing.as_ref().map(|e| e.added_at.clone()).unwrap_or_else(|| now.clone()),
                    updated_at: now,
                    play_activity: existing.and_then(|e| e.play_activity),
                });
                true
            }
            "accept" => {
                self.state.record_seen(&env.id);
                let existing = self.state.friends.iter().find(|f| f.friend_code.to_ascii_uppercase() == sender).cloned();
                self.upsert_friend(FriendRecord {
                    friend_code: sender,
                    display_name: env.sender_name.clone(),
                    signing_public_key_base64: env.sender_signing_pub_key.clone(),
                    agreement_public_key_base64: env.sender_agreement_pub_key.clone(),
                    state: FriendState::Accepted,
                    presence: FriendPresence::Online,
                    current_title_id: None,
                    current_game_name: None,
                    last_seen: Some(now.clone()),
                    last_host_hint: host_hint.or_else(|| existing.as_ref().and_then(|e| e.last_host_hint.clone())),
                    last_port_hint: port_hint.or_else(|| existing.as_ref().and_then(|e| e.last_port_hint)),
                    unread_count: existing.as_ref().map(|e| e.unread_count).unwrap_or(0),
                    added_at: existing.as_ref().map(|e| e.added_at.clone()).unwrap_or_else(|| now.clone()),
                    updated_at: now,
                    play_activity: existing.and_then(|e| e.play_activity),
                });
                true
            }
            "encryptedMessage" => {
                let Some(idx) = self.state.friends.iter().position(|f| {
                    f.friend_code.to_ascii_uppercase() == sender && f.state == FriendState::Accepted
                }) else {
                    return false;
                };
                let (Some(c_b64), Ok(a_key), Ok(peer_raw)) = (
                    env.ciphertext_base64.as_deref(),
                    self.key_bundle.agreement_secret(),
                    B64.decode(&env.sender_agreement_pub_key),
                ) else {
                    return true;
                };
                let Ok(peer_arr): Result<[u8; 32], _> = peer_raw.try_into() else {
                    return true;
                };
                let Ok(cipher) = B64.decode(c_b64) else {
                    return true;
                };
                let Ok(plain) = decrypt_e2ee(&cipher, &a_key, &peer_arr, &env.id.to_ascii_uppercase()) else {
                    return true;
                };
                let Ok(wire) = serde_json::from_slice::<SocialWirePayload>(&plain) else {
                    return true;
                };
                self.state.record_seen(&env.id);
                let body_text: String = wire.body.unwrap_or_default().chars().take(MAX_MESSAGE_LEN).collect();
                let mid = wire
                    .message_id
                    .unwrap_or_else(|| env.id.clone())
                    .to_ascii_uppercase();
                self.state.messages.push(SocialMessage {
                    id: mid,
                    conversation_id: sender.clone(),
                    sender_code: sender,
                    recipient_code: id.friend_code,
                    kind: wire.message_kind.unwrap_or(SocialMessageKind::Text),
                    body: body_text,
                    invite_url: wire.invite_url,
                    title_id: wire.title_id,
                    game_name: wire.game_name,
                    created_at: now.clone(),
                    delivered_via: via,
                    is_read: false,
                });
                self.state.messages = trim_messages(std::mem::take(&mut self.state.messages));
                self.state.friends[idx].unread_count = self.state.friends[idx].unread_count.saturating_add(1);
                self.state.friends[idx].last_seen = Some(now.clone());
                if let Some(p) = wire.presence {
                    self.state.friends[idx].presence = p;
                }
                if let Some(h) = host_hint {
                    self.state.friends[idx].last_host_hint = Some(h);
                }
                if let Some(p) = port_hint {
                    self.state.friends[idx].last_port_hint = Some(p);
                }
                self.state.friends[idx].updated_at = now;
                true
            }
            _ => {
                self.state.record_seen(&env.id);
                true
            }
        }
    }

    fn update_friend_presence(&mut self, prof: &SocialPublicProfile) {
        let up = prof.friend_code.to_ascii_uppercase();
        if let Some(f) = self.state.friends.iter_mut().find(|f| f.friend_code.to_ascii_uppercase() == up) {
            f.presence = prof.presence;
            f.current_title_id = prof.current_title_id.clone();
            f.current_game_name = prof.current_game_name.clone();
            f.last_seen = Some(unix_to_iso8601(prof.last_seen.max(0.0) as u64));
            if !prof.display_name.is_empty() {
                f.display_name = prof.display_name.clone();
            }
            if !prof.signing_public_key_base64.is_empty() {
                f.signing_public_key_base64 = prof.signing_public_key_base64.clone();
            }
            if !prof.agreement_public_key_base64.is_empty() {
                f.agreement_public_key_base64 = prof.agreement_public_key_base64.clone();
            }
            if prof.play_activity.is_some() {
                f.play_activity = prof.play_activity.clone();
            }
        }
    }

    fn upsert_friend(&mut self, rec: FriendRecord) {
        let up = rec.friend_code.to_ascii_uppercase();
        if let Some(idx) = self.state.friends.iter().position(|f| f.friend_code.to_ascii_uppercase() == up) {
            self.state.friends[idx] = rec;
        } else {
            self.state.friends.push(rec);
            self.state.friends.sort_by(|a, b| a.friend_code.cmp(&b.friend_code));
        }
    }
}
