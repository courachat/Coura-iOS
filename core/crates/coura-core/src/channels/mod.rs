// Broadcast channels: key derivations, tags, invitation links, item wrapping and join packets.
//
// Specification: docs/CHANNELS.md. Section numbers below (§x) refer to it.
//
// This module only does crypto and encoding, like `invite`: no I/O, no clock (times come in as
// parameters), no storage. The platform publishes and fetches events, keeps state, and decides
// what to show.

use crate::crypto::nip44;
use crate::error::{CouraError, CouraResult};
use crate::nostr::event::{Event, UnsignedEvent};
use crate::nostr::keys::{sign_schnorr, verify_schnorr};
use crate::platform::SecretKey32;
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64URL, Engine};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use rand::RngCore;
use secp256k1::{Secp256k1, SecretKey, XOnlyPublicKey};
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

type HmacSha256 = Hmac<Sha256>;

pub const LINK_VERSION: u8 = 1;
pub const LINK_PREFIX: &str = "https://link.courachat.org/channel#";
// Inner events are never published as is (§4.1).
pub const KIND_ITEM: u32 = 6078;
// Outer events look like any COURA link-conversation message (§4.2).
pub const KIND_OUTER: u32 = 1059;
pub const EPOCH_SECS: u64 = 7 * 24 * 3600;
// Number of epochs queried at once for history (§4.3).
pub const HISTORY_WINDOW_EPOCHS: u64 = 8;
pub const MAX_NAME_CHARS: usize = 64;
pub const MAX_LINK_RELAYS: usize = 3;
const MAX_WAKE_LEN: usize = 64;
const JOIN_PACKET_VERSION: &str = "1";

const HKDF_SALT: &[u8] = b"coura-channel-v1";
const INFO_ENC: &[u8] = b"COURA-CHANNEL-ENC-V1";
const INFO_TAG: &[u8] = b"COURA-CHANNEL-TAG-V1";
const INFO_MEMBER: &[u8] = b"COURA-CHANNEL-MEMBER-V1";
const INFO_OUTER: &[u8] = b"COURA-CHANNEL-OUTER-V1";
const INFO_LINK: &[u8] = b"COURA-CHANNEL-LINK-V1";
const INFO_BACKUP_ENC: &[u8] = b"COURA-CHANNEL-BACKUP-ENC-V1";
const INFO_BACKUP_D: &[u8] = b"COURA-CHANNEL-BACKUP-D-V1";
const DOMAIN_TAG: &[u8] = b"COURA-CHANNEL-TAG-V1";
const DOMAIN_COMMENT: &[u8] = b"COURA-CHANNEL-COMMENT-V1";
const DOMAIN_MEMBER_TAG: &[u8] = b"COURA-CHANNEL-MEMBER-TAG-V1";
const DOMAIN_JOIN: &[u8] = b"COURA-CHANNEL-JOIN-V1";
const DOMAIN_FPR: &[u8] = b"COURA-CHANNEL-FPR-V1";
const INFO_KEM: &[u8] = b"COURA-CHANNEL-KEM-V1";
const DOMAIN_ATTEST: &[u8] = b"COURA-CHANNEL-ATTEST-V2";
const DOMAIN_STAFF_OUTER: &[u8] = b"COURA-CHANNEL-STAFF-OUTER-V1";
const INFO_KEM_ENC: &[u8] = b"COURA-CHANNEL-KEM-ENC-V1";
const INFO_MEMBER_PQ: &[u8] = b"COURA-CHANNEL-MEMBER-PQ-V1";
// Start of an outer event's content that carries a Kyber ciphertext before the NIP-44 payload
// (§2.4). NIP-44 payloads are standard base64: they never contain ':'.
const KEM_CT_PREFIX: &str = "k1:";

// Key generation (§2)

pub struct KeyPair {
    pub secret: Zeroizing<[u8; 32]>,
    pub public: [u8; 32],
}

// Channel identity (§2.1) and per-link keys (§3.1) are plain random key pairs.
pub fn random_keypair() -> KeyPair {
    let mut bytes = Zeroizing::new([0u8; 32]);
    loop {
        rand::thread_rng().fill_bytes(bytes.as_mut());
        if let Ok(kp) = keypair_from_secret(bytes.as_ref()) {
            return kp;
        }
    }
}

pub fn public_key(secret: &[u8; 32]) -> CouraResult<[u8; 32]> {
    Ok(keypair_from_secret(secret)?.public)
}

// One content key generation (§2.1).
pub fn random_content_key() -> SecretKey32 {
    let mut k = SecretKey32::zero();
    rand::thread_rng().fill_bytes(&mut k.0);
    k
}

pub fn enc_key(content_key: &SecretKey32) -> SecretKey32 {
    hkdf(content_key.as_bytes(), &[INFO_ENC])
}

pub fn tag_key(content_key: &SecretKey32) -> SecretKey32 {
    hkdf(content_key.as_bytes(), &[INFO_TAG])
}

// The reader's pseudonym in a channel (§2.2): the same account always gets the same one in a
// given channel, unrelated ones elsewhere.
pub fn member_keypair(account_sk: &[u8; 32], channel_pk: &[u8; 32]) -> CouraResult<KeyPair> {
    derive_keypair(account_sk, &[INFO_MEMBER, channel_pk])
}

// Shared by the creator (channel_sk, member_pk) and the member (member_sk, channel_pk) (§2.3).
pub fn member_conv(own_sk: &[u8; 32], other_pk: &[u8; 32]) -> CouraResult<SecretKey32> {
    let sk = SecretKey::from_slice(own_sk)?;
    let pk = nip44::parse_xonly_pubkey(&hex::encode(other_pk))?;
    nip44::conversation_key(&sk, &pk)
}

// Post-quantum creator–member key (§2.4)
//
// The creator–member channel carries every content key, so its key is hybrid: the secp256k1
// conversation key above combined with a Kyber-1024 shared secret (libsignal's implementation,
// the same KEM as Signal's PQXDH). Recording that channel today and breaking secp256k1 later is
// not enough to read it.

// The member's Kyber key pair, derived from its pseudonym key: nothing more to store or back up.
fn member_kem_keypair(member_sk: &[u8; 32]) -> libsignal_protocol::kem::KeyPair {
    use rand09::SeedableRng as _;
    let seed = hkdf(member_sk, &[INFO_KEM]);
    let mut rng = rand_chacha09::ChaCha20Rng::from_seed(seed.0);
    libsignal_protocol::kem::KeyPair::generate(libsignal_protocol::kem::KeyType::Kyber1024, &mut rng)
}

// Sent in the join packet (§6).
pub fn member_kem_public(member_sk: &[u8; 32]) -> Vec<u8> {
    member_kem_keypair(member_sk).public_key.serialize().to_vec()
}

fn combine_member_pq(classic: &SecretKey32, kem_ss: &[u8], kem_ct: &[u8], kem_pk: &[u8]) -> SecretKey32 {
    let mut ikm = Zeroizing::new(Vec::with_capacity(32 + kem_ss.len()));
    ikm.extend_from_slice(classic.as_bytes());
    ikm.extend_from_slice(kem_ss);
    let ct_hash: [u8; 32] = Sha256::digest(kem_ct).into();
    let pk_hash: [u8; 32] = Sha256::digest(kem_pk).into();
    hkdf(&ikm, &[INFO_MEMBER_PQ, &ct_hash, &pk_hash])
}

pub struct MemberPq {
    pub conv: SecretKey32,
    // Kyber ciphertext, sent with the welcome so the member derives the same key.
    pub kem_ct: Vec<u8>,
}

// Creator side. Deterministic for a given (channel, member, Kyber key): the encapsulation
// randomness is derived from channel_sk, so a welcome sent again carries the same ciphertext and
// gives the same key, and the creator only keeps the 32-byte result.
pub fn member_encapsulate(channel_sk: &[u8; 32], member_pk: &[u8; 32], kem_pk: &[u8]) -> CouraResult<MemberPq> {
    use rand09::SeedableRng as _;
    let pk = libsignal_protocol::kem::PublicKey::deserialize(kem_pk).map_err(|_| CouraError::InvalidKey)?;
    if pk.key_type() != libsignal_protocol::kem::KeyType::Kyber1024 {
        return Err(CouraError::InvalidKey);
    }
    let pk_hash: [u8; 32] = Sha256::digest(kem_pk).into();
    let seed = hkdf(channel_sk, &[INFO_KEM_ENC, member_pk, &pk_hash]);
    let mut rng = rand_chacha09::ChaCha20Rng::from_seed(seed.0);
    let (ss, ct) = pk.encapsulate(&mut rng).map_err(|_| CouraError::Internal("kem".into()))?;
    let ss = Zeroizing::new(ss.to_vec());
    let classic = member_conv(channel_sk, member_pk)?;
    Ok(MemberPq { conv: combine_member_pq(&classic, &ss, &ct, kem_pk), kem_ct: ct.to_vec() })
}

// Member side: the key from the ciphertext found in a welcome.
pub fn member_decapsulate(member_sk: &[u8; 32], channel_pk: &[u8; 32], kem_ct: &[u8]) -> CouraResult<SecretKey32> {
    let kp = member_kem_keypair(member_sk);
    let ct: Box<[u8]> = kem_ct.into();
    let ss = Zeroizing::new(kp.secret_key.decapsulate(&ct).map_err(|_| CouraError::DecryptionFailed)?.to_vec());
    let classic = member_conv(member_sk, channel_pk)?;
    Ok(combine_member_pq(&classic, &ss, kem_ct, &kp.public_key.serialize()))
}

// Membership attestation (§7.4)
//
// The creator's signature that a pseudonym was admitted for one key generation. Every item a
// member signs (comment, vote, reaction, room post…) carries the attestation for the generation of
// the key it is encrypted with: a throwaway pseudonym, or a removed member under a newer key, has
// none. Bound to the generation, never to a time (an item's time is chosen by its author).
// `joined_day` is the end of the UTC day the creator admitted the member (its own clock): polls of
// open channels count only members admitted before them (§7.4), and the day alone tells others
// nothing more precise.
fn attest_digest(channel_pk: &[u8; 32], member_pk: &[u8; 32], generation: u32, joined_day: u64) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(DOMAIN_ATTEST);
    h.update(channel_pk);
    h.update(member_pk);
    h.update(generation.to_be_bytes());
    h.update(joined_day.to_be_bytes());
    h.finalize().into()
}

pub fn attest(channel_sk: &[u8; 32], member_pk: &[u8; 32], generation: u32, joined_day: u64) -> CouraResult<[u8; 64]> {
    let channel_pk = public_key(channel_sk)?;
    sign_schnorr(&attest_digest(&channel_pk, member_pk, generation, joined_day), channel_sk)
}

pub fn verify_attest(channel_pk: &[u8; 32], member_pk: &[u8; 32], generation: u32, joined_day: u64, sig: &[u8; 64]) -> bool {
    verify_schnorr(&attest_digest(channel_pk, member_pk, generation, joined_day), sig, channel_pk)
}

// The Kyber ciphertext an outer event carries, if any (§2.4).
pub fn outer_kem_ct(outer: &Event) -> CouraResult<Option<Vec<u8>>> {
    match outer.content.strip_prefix(KEM_CT_PREFIX) {
        None => Ok(None),
        Some(rest) => {
            let (ct, _) = rest.split_once(':').ok_or(CouraError::InvalidFormat)?;
            Ok(Some(B64URL.decode(ct.as_bytes())?))
        }
    }
}

fn outer_payload(content: &str) -> CouraResult<&str> {
    match content.strip_prefix(KEM_CT_PREFIX) {
        None => Ok(content),
        Some(rest) => Ok(rest.split_once(':').ok_or(CouraError::InvalidFormat)?.1),
    }
}

// Staff outer keys (§4.2b)
//
// The creator's and administrators' items in a channel are published from one outer key per
// signer, per content generation and per week, which every reader can compute from public data:
// readers then ask relays for those authors only, and junk that anyone holding the link sends
// under the same tags can no longer push the posts out. The tweak is public (from the tag key);
// only the signer, who holds the base secret, can sign with the tweaked key.
fn staff_tweak(tag_key: &SecretKey32, epoch: u64, staff_pk: &[u8; 32]) -> CouraResult<secp256k1::Scalar> {
    for ctr in 0u8..=255 {
        let mut mac = HmacSha256::new_from_slice(tag_key.as_bytes()).expect("HMAC accepts any key size");
        mac.update(DOMAIN_STAFF_OUTER);
        mac.update(&epoch.to_be_bytes());
        mac.update(staff_pk);
        mac.update(&[ctr]);
        let bytes: [u8; 32] = mac.finalize().into_bytes().into();
        if let Ok(t) = secp256k1::Scalar::from_be_bytes(bytes) {
            return Ok(t);
        }
    }
    Err(CouraError::InvalidKey)
}

pub fn staff_outer_keypair(signing_sk: &[u8; 32], tag_key: &SecretKey32, epoch: u64) -> CouraResult<KeyPair> {
    let secp = Secp256k1::new();
    let base = keypair_from_secret(signing_sk)?;
    let kp = secp256k1::Keypair::from_seckey_slice(&secp, signing_sk)?;
    let tweaked = kp.add_xonly_tweak(&secp, &staff_tweak(tag_key, epoch, &base.public)?)?;
    let (xonly, _) = tweaked.x_only_public_key();
    let mut secret = Zeroizing::new([0u8; 32]);
    secret.copy_from_slice(&tweaked.secret_bytes());
    Ok(KeyPair { secret, public: xonly.serialize() })
}

// What a reader computes for each staff member (channel_pk, an administrator's member_pk).
pub fn staff_outer_pubkey(staff_pk: &[u8; 32], tag_key: &SecretKey32, epoch: u64) -> CouraResult<[u8; 32]> {
    let secp = Secp256k1::new();
    let pk = XOnlyPublicKey::from_slice(staff_pk)?;
    let (tweaked, _) = pk.add_tweak(&secp, &staff_tweak(tag_key, epoch, staff_pk)?)?;
    Ok(tweaked.serialize())
}

// NIP-09 deletion of a staff item, signed with the weekly key that published it.
pub fn staff_deletion_event(
    signing_sk: &[u8; 32],
    tag_key: &SecretKey32,
    epoch: u64,
    outer_id: &str,
    created_at: u64,
) -> CouraResult<Event> {
    let outer_kp = staff_outer_keypair(signing_sk, tag_key, epoch)?;
    let tags = vec![
        vec!["e".to_string(), outer_id.to_string()],
        vec!["k".to_string(), KIND_OUTER.to_string()],
    ];
    UnsignedEvent::new(hex::encode(outer_kp.public), created_at, 5, tags, String::new())
        .sign(&outer_kp.secret[..])
}

// Per-item outer signing key, derived from the key that signs the inner event (§4.2), so its
// author can delete it later without storing anything.
pub fn outer_keypair(signing_sk: &[u8; 32], inner_id: &[u8; 32]) -> CouraResult<KeyPair> {
    derive_keypair(signing_sk, &[INFO_OUTER, inner_id])
}

// Key protecting a link's state on relays (§3.4): anyone holding the link can derive it.
pub fn link_key(invite_pk: &[u8; 32]) -> SecretKey32 {
    hkdf(invite_pk, &[INFO_LINK])
}

// Encrypted backup of an account's channel state (§9).
pub fn backup_key(account_sk: &[u8; 32]) -> SecretKey32 {
    hkdf(account_sk, &[INFO_BACKUP_ENC])
}

pub fn backup_d(account_sk: &[u8; 32], part: u32) -> String {
    hex::encode(hkdf(account_sk, &[INFO_BACKUP_D, &part.to_be_bytes()]).as_bytes())
}

// Tags (§4.3, §2.3, §3.1)

pub fn epoch_of(t: u64) -> u64 {
    t / EPOCH_SECS
}

pub fn channel_tag(tag_key: &SecretKey32, epoch: u64) -> String {
    hmac_hex(tag_key.as_bytes(), &[DOMAIN_TAG, &epoch.to_be_bytes()])
}

pub fn comment_tag(tag_key: &SecretKey32, post_id: &[u8; 32]) -> String {
    hmac_hex(tag_key.as_bytes(), &[DOMAIN_COMMENT, post_id])
}

pub fn member_tag(member_conv: &SecretKey32, epoch: u64) -> String {
    hmac_hex(member_conv.as_bytes(), &[DOMAIN_MEMBER_TAG, &epoch.to_be_bytes()])
}

pub fn join_tag(invite_pk: &[u8; 32]) -> String {
    let mut h = Sha256::new();
    h.update(DOMAIN_JOIN);
    h.update(invite_pk);
    hex::encode(h.finalize())
}

// Fingerprint (§10b): 30 decimal digits in 6 groups of 5.
pub fn fingerprint(channel_pk: &[u8; 32]) -> String {
    let mut h = Sha256::new();
    h.update(DOMAIN_FPR);
    h.update(channel_pk);
    let digits = decimal_digits(&h.finalize().into());
    digits[..30]
        .as_bytes()
        .chunks(5)
        .map(|c| std::str::from_utf8(c).expect("ASCII digits"))
        .collect::<Vec<_>>()
        .join(" ")
}

// Invitation link (§3.2)

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChannelLink {
    pub channel_pk: [u8; 32],
    pub invite_pk: [u8; 32],
    // 0 when the link does not expire.
    pub expires_at: u64,
    pub name: String,
    pub wake_id: Vec<u8>,
    pub relays: Vec<String>,
}

impl ChannelLink {
    pub fn to_token(&self) -> CouraResult<String> {
        validate_name(&self.name)?;
        if self.wake_id.len() > MAX_WAKE_LEN {
            return Err(CouraError::InvalidFormat);
        }
        validate_relays(&self.relays)?;
        let mut raw = Vec::with_capacity(128);
        raw.push(LINK_VERSION);
        raw.extend_from_slice(&self.channel_pk);
        raw.extend_from_slice(&self.invite_pk);
        raw.extend_from_slice(&self.expires_at.to_be_bytes());
        raw.push(self.name.len() as u8);
        raw.extend_from_slice(self.name.as_bytes());
        raw.push(self.wake_id.len() as u8);
        raw.extend_from_slice(&self.wake_id);
        raw.extend_from_slice(self.relays.join("\n").as_bytes());
        Ok(B64URL.encode(raw))
    }

    pub fn to_link(&self) -> CouraResult<String> {
        Ok(format!("{LINK_PREFIX}{}", self.to_token()?))
    }

    // Accepts the full link (any host: only the fragment matters) or the token alone.
    pub fn parse(link_or_token: &str) -> CouraResult<Self> {
        let trimmed = link_or_token.trim();
        let token = match trimmed.rsplit_once('#') {
            Some((_, frag)) => frag,
            None => trimmed,
        };
        let raw = B64URL.decode(token.as_bytes())?;
        let mut r = Reader { buf: &raw, pos: 0 };
        if r.byte()? != LINK_VERSION {
            return Err(CouraError::InvalidFormat);
        }
        let channel_pk = r.array32()?;
        let invite_pk = r.array32()?;
        let expires_at = u64::from_be_bytes(r.take(8)?.try_into().expect("8 bytes"));
        let name_len = r.byte()? as usize;
        let name = std::str::from_utf8(r.take(name_len)?)
            .map_err(|_| CouraError::InvalidFormat)?
            .to_string();
        let wake_len = r.byte()? as usize;
        if wake_len > MAX_WAKE_LEN {
            return Err(CouraError::InvalidFormat);
        }
        let wake_id = r.take(wake_len)?.to_vec();
        let rest = std::str::from_utf8(r.rest()).map_err(|_| CouraError::InvalidFormat)?;
        let relays: Vec<String> = if rest.is_empty() {
            Vec::new()
        } else {
            rest.split('\n').map(str::to_string).collect()
        };
        validate_name(&name)?;
        validate_relays(&relays)?;
        for pk in [&channel_pk, &invite_pk] {
            XOnlyPublicKey::from_slice(pk)?;
        }
        Ok(Self { channel_pk, invite_pk, expires_at, name, wake_id, relays })
    }
}

// Items (§4)

pub struct WrapParams<'a> {
    // Key signing the inner event: channel_sk, or member_sk for a member's comment or leave.
    pub signing_sk: &'a [u8; 32],
    // JSON item (§5).
    pub content: &'a str,
    // Real time of writing (inner created_at).
    pub created_at: u64,
    // Publication time (outer created_at), also used to pick the epoch of rotating tags.
    pub published_at: u64,
    // NIP-44 conversation key: enc_key[g], member_conv or link_key.
    pub conv_key: &'a SecretKey32,
    pub tag: &'a str,
    // NIP-40 expiry of the outer event, if any.
    pub expiration: Option<u64>,
    // Kyber ciphertext to carry in front of the payload (a welcome, §2.4).
    pub kem_ct: Option<&'a [u8]>,
    // A staff item in a channel: published from the signer's weekly key for this tag key (§4.2b)
    // instead of a per-item key.
    pub staff_tag_key: Option<&'a SecretKey32>,
    // NIP-13 proof of work on the outer event (0: none), asked by a relay whose tag is flooded.
    pub pow_bits: u8,
}

pub struct Wrapped {
    pub inner: Event,
    pub outer: Event,
}

pub fn wrap(p: &WrapParams) -> CouraResult<Wrapped> {
    let signer = keypair_from_secret(p.signing_sk)?;
    let inner = UnsignedEvent::new(
        hex::encode(signer.public),
        p.created_at,
        KIND_ITEM,
        Vec::new(),
        p.content.to_string(),
    )
    .sign(p.signing_sk)?;
    let inner_id = hex32(&inner.id)?;
    let outer_kp = match p.staff_tag_key {
        Some(tk) => staff_outer_keypair(p.signing_sk, tk, epoch_of(p.published_at))?,
        None => outer_keypair(p.signing_sk, &inner_id)?,
    };
    let mut body = nip44::encrypt_with_nonce(inner.to_json().as_bytes(), p.conv_key, &random_nonce())?;
    if let Some(ct) = p.kem_ct {
        body = format!("{KEM_CT_PREFIX}{}:{body}", B64URL.encode(ct));
    }
    let mut tags = vec![vec!["h".to_string(), p.tag.to_string()]];
    if let Some(exp) = p.expiration {
        tags.push(vec!["expiration".to_string(), exp.to_string()]);
    }
    let outer_pk = hex::encode(outer_kp.public);
    if p.pow_bits > 0 {
        // NIP-13: a "nonce" tag committing to the target, bumped until the id reaches it.
        let bits = p.pow_bits.min(MAX_POW_BITS);
        let mut nonce: u64 = 0;
        loop {
            let mut t = tags.clone();
            t.push(vec!["nonce".to_string(), nonce.to_string(), bits.to_string()]);
            let candidate = UnsignedEvent::new(outer_pk.clone(), p.published_at, KIND_OUTER, t, body.clone());
            if leading_zero_bits(&candidate.compute_id()) >= u32::from(bits) {
                let outer = candidate.sign(&outer_kp.secret[..])?;
                return Ok(Wrapped { inner, outer });
            }
            nonce += 1;
        }
    }
    let outer = UnsignedEvent::new(outer_pk, p.published_at, KIND_OUTER, tags, body)
        .sign(&outer_kp.secret[..])?;
    Ok(Wrapped { inner, outer })
}

// Above this, a phone would compute for minutes: a relay asking more is not followed further.
const MAX_POW_BITS: u8 = 20;

fn leading_zero_bits(id: &[u8; 32]) -> u32 {
    let mut n = 0;
    for b in id {
        if *b == 0 {
            n += 8;
            continue;
        }
        return n + b.leading_zeros();
    }
    n
}

// Opens an outer event (§8 steps 1 to 4, except the tag and author policy, which depend on the
// context and stay with the caller: who may sign depends on where the item was found).
pub fn unwrap(outer: &Event, conv_key: &SecretKey32) -> CouraResult<Event> {
    if outer.kind != KIND_OUTER || !outer.verify()? {
        return Err(CouraError::SignatureFailed);
    }
    let plain = nip44::decrypt_payload(outer_payload(&outer.content)?, conv_key)?;
    let inner: Event = serde_json::from_slice(&plain).map_err(|_| CouraError::InvalidFormat)?;
    if inner.kind != KIND_ITEM || !inner.verify()? {
        return Err(CouraError::SignatureFailed);
    }
    Ok(inner)
}

// Backup (§9): one addressable event (NIP-78, kind 30078) per part, signed with the account key,
// content encrypted with backup_key. Each new version replaces the previous one on relays.
pub const KIND_BACKUP: u32 = 30078;
pub const MAX_BACKUP_PART_BYTES: usize = 32 * 1024;

pub fn backup_event(account_sk: &[u8; 32], part: u32, plaintext: &str, created_at: u64) -> CouraResult<Event> {
    if plaintext.is_empty() || plaintext.len() > MAX_BACKUP_PART_BYTES {
        return Err(CouraError::InvalidFormat);
    }
    let body = nip44::encrypt_with_nonce(plaintext.as_bytes(), &backup_key(account_sk), &random_nonce())?;
    let tags = vec![vec!["d".to_string(), backup_d(account_sk, part)]];
    UnsignedEvent::new(hex::encode(public_key(account_sk)?), created_at, KIND_BACKUP, tags, body)
        .sign(account_sk)
}

// Opens a backup part fetched from relays: it must be signed by this account and carry the
// expected d tag for that part.
pub fn backup_open(account_sk: &[u8; 32], part: u32, event: &Event) -> CouraResult<String> {
    let expected_d = backup_d(account_sk, part);
    let d_ok = event.tags.iter().any(|t| t.len() >= 2 && t[0] == "d" && t[1] == expected_d);
    if event.kind != KIND_BACKUP
        || event.pubkey != hex::encode(public_key(account_sk)?)
        || !d_ok
        || !event.verify()?
    {
        return Err(CouraError::SignatureFailed);
    }
    let plain = nip44::decrypt_payload(&event.content, &backup_key(account_sk))?;
    String::from_utf8(plain).map_err(|_| CouraError::InvalidFormat)
}

// NIP-09 deletion request for an item's outer event (§5.2), signed with that event's derived
// outer key: relays that honor NIP-09 accept it since it comes from the same key.
pub fn deletion_event(
    signing_sk: &[u8; 32],
    inner_id: &[u8; 32],
    outer_id: &str,
    created_at: u64,
) -> CouraResult<Event> {
    let outer_kp = outer_keypair(signing_sk, inner_id)?;
    let tags = vec![
        vec!["e".to_string(), outer_id.to_string()],
        vec!["k".to_string(), KIND_OUTER.to_string()],
    ];
    UnsignedEvent::new(hex::encode(outer_kp.public), created_at, 5, tags, String::new())
        .sign(&outer_kp.secret[..])
}

// Join packet (§6)

pub struct JoinPacket {
    // "1.<throwaway key hex>.<NIP-44 payload>", published under join_tag.
    pub sealed: String,
}

// A join packet carries the member's Kyber public key (§2.4); a leave packet (sealed to
// channel_pk, §6) does not need it.
// `ts` is the time of writing, covered by the proof: a copy of an old packet republished under a
// new outer time still says when it was really written.
pub fn seal_join(invite_pk: &[u8; 32], member: &KeyPair, ts: u64) -> CouraResult<JoinPacket> {
    seal_packet(invite_pk, member, true, ts)
}

pub fn seal_leave(channel_pk: &[u8; 32], member: &KeyPair, ts: u64) -> CouraResult<JoinPacket> {
    seal_packet(channel_pk, member, false, ts)
}

fn seal_packet(invite_pk: &[u8; 32], member: &KeyPair, with_kem: bool, ts: u64) -> CouraResult<JoinPacket> {
    let eph = random_keypair();
    let conv = member_conv(&eph.secret, invite_pk)?;
    let kem_pk = if with_kem { Some(member_kem_public(&member.secret)) } else { None };
    // The proof covers the Kyber key too: whoever can open the packet (the link's key is shared
    // with administrators) cannot swap in another one.
    let proof = sign_schnorr(&join_proof_digest(invite_pk, &eph.public, ts, kem_pk.as_deref()), &member.secret[..])?;
    let mut json = serde_json::json!({
        "t": "join",
        "member_pk": hex::encode(member.public),
        "ts": ts,
        "proof": hex::encode(proof),
    });
    if let Some(k) = &kem_pk {
        json["kem_pk"] = serde_json::Value::String(B64URL.encode(k));
    }
    let body = json.to_string();
    let payload = nip44::encrypt_with_nonce(body.as_bytes(), &conv, &random_nonce())?;
    Ok(JoinPacket {
        sealed: format!("{JOIN_PACKET_VERSION}.{}.{payload}", hex::encode(eph.public)),
    })
}

pub struct OpenedJoin {
    pub member_pk: [u8; 32],
    // Absent in a leave packet.
    pub kem_pk: Option<Vec<u8>>,
    // Signed time of writing.
    pub ts: u64,
    // The packet's throwaway key: one per packet written, so copies share it.
    pub eph_pub: [u8; 32],
}

// Returns the joining member's pseudonym (and Kyber key) once its proof is checked.
pub fn open_join(invite_sk: &[u8; 32], sealed: &str) -> CouraResult<OpenedJoin> {
    let mut parts = sealed.trim().splitn(3, '.');
    let (version, eph_hex, body) = match (parts.next(), parts.next(), parts.next()) {
        (Some(v), Some(e), Some(b)) => (v, e, b),
        _ => return Err(CouraError::InvalidFormat),
    };
    if version != JOIN_PACKET_VERSION {
        return Err(CouraError::InvalidFormat);
    }
    let eph_pub = hex32(eph_hex)?;
    let conv = member_conv(invite_sk, &eph_pub)?;
    let plain = nip44::decrypt_payload(body, &conv)?;
    let v: serde_json::Value = serde_json::from_slice(&plain).map_err(|_| CouraError::InvalidFormat)?;
    if v["t"] != "join" {
        return Err(CouraError::InvalidFormat);
    }
    let member_pk = hex32(v["member_pk"].as_str().ok_or(CouraError::InvalidFormat)?)?;
    let proof_bytes = hex::decode(v["proof"].as_str().ok_or(CouraError::InvalidFormat)?)?;
    let proof: [u8; 64] = proof_bytes.try_into().map_err(|_| CouraError::InvalidFormat)?;
    let invite_pk = keypair_from_secret(invite_sk)?.public;
    let kem_pk = match v["kem_pk"].as_str() {
        Some(s) => Some(B64URL.decode(s.as_bytes())?),
        None => None,
    };
    let ts = v["ts"].as_u64().ok_or(CouraError::InvalidFormat)?;
    if !verify_schnorr(&join_proof_digest(&invite_pk, &eph_pub, ts, kem_pk.as_deref()), &proof, &member_pk) {
        return Err(CouraError::SignatureFailed);
    }
    Ok(OpenedJoin { member_pk, kem_pk, ts, eph_pub })
}

fn join_proof_digest(invite_pk: &[u8; 32], eph_pub: &[u8; 32], ts: u64, kem_pk: Option<&[u8]>) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(DOMAIN_JOIN);
    h.update(invite_pk);
    h.update(eph_pub);
    h.update(ts.to_be_bytes());
    if let Some(k) = kem_pk {
        h.update(Sha256::digest(k));
    }
    h.finalize().into()
}

// Utilities

fn hkdf(ikm: &[u8], info: &[&[u8]]) -> SecretKey32 {
    let hk = Hkdf::<Sha256>::new(Some(HKDF_SALT), ikm);
    let info: Vec<u8> = info.concat();
    let mut out = SecretKey32::zero();
    hk.expand(&info, &mut out.0).expect("32 bytes is a valid HKDF-SHA256 length");
    out
}

// Derived private key: a trailing counter byte is bumped in the (~2^-128) case where the output is
// not a valid scalar.
fn derive_keypair(ikm: &[u8], info: &[&[u8]]) -> CouraResult<KeyPair> {
    for ctr in 0u8..=255 {
        let mut parts = info.to_vec();
        let c = [ctr];
        parts.push(&c);
        let k = hkdf(ikm, &parts);
        if let Ok(kp) = keypair_from_secret(k.as_bytes()) {
            return Ok(kp);
        }
    }
    Err(CouraError::InvalidKey)
}

fn keypair_from_secret(secret: &[u8]) -> CouraResult<KeyPair> {
    let sk = SecretKey::from_slice(secret)?;
    let secp = Secp256k1::new();
    let (xonly, _) = XOnlyPublicKey::from_keypair(&sk.keypair(&secp));
    let mut s = Zeroizing::new([0u8; 32]);
    s.copy_from_slice(secret);
    Ok(KeyPair { secret: s, public: xonly.serialize() })
}

fn hmac_hex(key: &[u8], parts: &[&[u8]]) -> String {
    let mut mac = HmacSha256::new_from_slice(key).expect("HMAC accepts any key size");
    for p in parts {
        mac.update(p);
    }
    hex::encode(mac.finalize().into_bytes())
}

fn random_nonce() -> [u8; 32] {
    let mut nonce = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut nonce);
    nonce
}

fn hex32(s: &str) -> CouraResult<[u8; 32]> {
    hex::decode(s)?.try_into().map_err(|_| CouraError::InvalidFormat)
}

fn validate_name(name: &str) -> CouraResult<()> {
    let chars = name.chars().count();
    if chars == 0 || chars > MAX_NAME_CHARS || name.len() > 255 {
        return Err(CouraError::InvalidFormat);
    }
    Ok(())
}

fn validate_relays(relays: &[String]) -> CouraResult<()> {
    if relays.len() > MAX_LINK_RELAYS
        || relays.iter().any(|r| !r.starts_with("wss://") || r.contains('\n') || r.len() <= 6)
    {
        return Err(CouraError::InvalidFormat);
    }
    Ok(())
}

// Decimal representation of a 256-bit big-endian integer, most significant digit first.
fn decimal_digits(n: &[u8; 32]) -> String {
    let mut num = n.to_vec();
    let mut digits = Vec::new();
    while num.iter().any(|&b| b != 0) {
        let mut rem = 0u32;
        for b in num.iter_mut() {
            let cur = (rem << 8) | *b as u32;
            *b = (cur / 10) as u8;
            rem = cur % 10;
        }
        digits.push(b'0' + rem as u8);
    }
    digits.reverse();
    // Pad on the left so there are always enough digits (a tiny hash would otherwise be shorter).
    let mut s = String::from_utf8(digits).expect("ASCII digits");
    while s.len() < 30 {
        s.insert(0, '0');
    }
    s
}

struct Reader<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    fn take(&mut self, n: usize) -> CouraResult<&'a [u8]> {
        let end = self.pos.checked_add(n).ok_or(CouraError::InvalidFormat)?;
        let s = self.buf.get(self.pos..end).ok_or(CouraError::InvalidFormat)?;
        self.pos = end;
        Ok(s)
    }
    fn byte(&mut self) -> CouraResult<u8> {
        Ok(self.take(1)?[0])
    }
    fn array32(&mut self) -> CouraResult<[u8; 32]> {
        Ok(self.take(32)?.try_into().expect("32 bytes"))
    }
    fn rest(&mut self) -> &'a [u8] {
        let s = &self.buf[self.pos..];
        self.pos = self.buf.len();
        s
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn link(name: &str, relays: Vec<&str>) -> ChannelLink {
        ChannelLink {
            channel_pk: random_keypair().public,
            invite_pk: random_keypair().public,
            expires_at: 1_790_000_000,
            name: name.to_string(),
            wake_id: vec![1, 2, 3],
            relays: relays.into_iter().map(str::to_string).collect(),
        }
    }

    #[test]
    fn link_roundtrip() {
        for l in [
            link("Les nouvelles d'Élan 🌍", vec![]),
            link("x", vec!["wss://nos.lol", "wss://nostr.mom"]),
            ChannelLink { expires_at: 0, wake_id: vec![], ..link("ع", vec!["wss://a.b"]) },
        ] {
            let url = l.to_link().unwrap();
            assert!(url.starts_with(LINK_PREFIX));
            assert_eq!(ChannelLink::parse(&url).unwrap(), l);
            assert_eq!(ChannelLink::parse(&l.to_token().unwrap()).unwrap(), l);
            // Only the fragment matters, whatever the host.
            assert_eq!(ChannelLink::parse(&format!("https://other.example/x#{}", l.to_token().unwrap())).unwrap(), l);
        }
    }

    #[test]
    fn link_rejects_bad_input() {
        assert!(link("", vec![]).to_token().is_err());
        assert!(link(&"a".repeat(65), vec![]).to_token().is_err());
        assert!(link("ok", vec!["https://nos.lol"]).to_token().is_err());
        assert!(link("ok", vec!["wss://a.b", "wss://c.d", "wss://e.f", "wss://g.h"]).to_token().is_err());

        let good = link("ok", vec![]).to_token().unwrap();
        let mut raw = B64URL.decode(&good).unwrap();
        raw[0] = 2;
        assert!(ChannelLink::parse(&B64URL.encode(&raw)).is_err(), "unknown version");
        let raw = B64URL.decode(&good).unwrap();
        assert!(ChannelLink::parse(&B64URL.encode(&raw[..raw.len() - 5])).is_err(), "truncated");
        let mut off_curve = B64URL.decode(&good).unwrap();
        off_curve[1..33].copy_from_slice(&[0xFF; 32]);
        assert!(ChannelLink::parse(&B64URL.encode(&off_curve)).is_err(), "point off the curve");
        assert!(ChannelLink::parse("").is_err());
        assert!(ChannelLink::parse("!!!").is_err());
    }

    #[test]
    fn content_keys_and_tags() {
        let ck = random_content_key();
        let (enc, tag) = (enc_key(&ck), tag_key(&ck));
        assert_ne!(enc.as_bytes(), tag.as_bytes());
        assert_ne!(enc.as_bytes(), ck.as_bytes());
        let e = epoch_of(1_790_000_000);
        assert_eq!(channel_tag(&tag, e), channel_tag(&tag, epoch_of(1_790_000_000 + 60)));
        assert_ne!(channel_tag(&tag, e), channel_tag(&tag, e + 1));
        assert_ne!(channel_tag(&tag, e), channel_tag(&tag_key(&random_content_key()), e));
        let post = [9u8; 32];
        assert_ne!(comment_tag(&tag, &post), comment_tag(&tag, &[8u8; 32]));
        assert_eq!(channel_tag(&tag, e).len(), 64);
    }

    #[test]
    fn member_pseudonym_is_stable_per_channel_and_unlinkable() {
        let account = *random_keypair().secret;
        let (c1, c2) = (random_keypair().public, random_keypair().public);
        let a = member_keypair(&account, &c1).unwrap();
        assert_eq!(a.public, member_keypair(&account, &c1).unwrap().public);
        assert_ne!(a.public, member_keypair(&account, &c2).unwrap().public);
        assert_ne!(a.public, member_keypair(&*random_keypair().secret, &c1).unwrap().public);
    }

    #[test]
    fn member_conv_is_shared_by_both_sides() {
        let channel = random_keypair();
        let member = member_keypair(&*random_keypair().secret, &channel.public).unwrap();
        let creator_side = member_conv(&channel.secret, &member.public).unwrap();
        let member_side = member_conv(&member.secret, &channel.public).unwrap();
        assert_eq!(creator_side.as_bytes(), member_side.as_bytes());
        assert_eq!(member_tag(&creator_side, 5), member_tag(&member_side, 5));
    }

    #[test]
    fn wrap_unwrap_roundtrip_and_outer_key_is_derivable() {
        let channel = random_keypair();
        let enc = enc_key(&random_content_key());
        let w = wrap(&WrapParams {
            signing_sk: &channel.secret,
            content: r#"{"t":"post","text":"Bonjour"}"#,
            created_at: 1_790_000_000,
            published_at: 1_790_000_005,
            conv_key: &enc,
            tag: "abc",
            expiration: Some(1_800_000_000),
            kem_ct: None,
            staff_tag_key: None, pow_bits: 0,
        })
        .unwrap();
        assert_eq!(w.outer.kind, KIND_OUTER);
        assert_eq!(w.outer.tags, vec![vec!["h".to_string(), "abc".to_string()], vec!["expiration".to_string(), "1800000000".to_string()]]);
        assert!(!w.outer.content.contains("Bonjour"));
        let inner = unwrap(&w.outer, &enc).unwrap();
        assert_eq!(inner, w.inner);
        assert_eq!(inner.pubkey, hex::encode(channel.public));
        assert_eq!(inner.created_at, 1_790_000_000);
        // The author can recompute the outer key (for a NIP-09 deletion) from the inner id alone.
        let outer_kp = outer_keypair(&channel.secret, &hex32(&inner.id).unwrap()).unwrap();
        assert_eq!(w.outer.pubkey, hex::encode(outer_kp.public));
        assert_ne!(w.outer.pubkey, inner.pubkey);
    }

    #[test]
    fn unwrap_rejects_wrong_key_and_tampering() {
        let channel = random_keypair();
        let enc = enc_key(&random_content_key());
        let w = wrap(&WrapParams {
            signing_sk: &channel.secret,
            content: "{}",
            created_at: 1,
            published_at: 1,
            conv_key: &enc,
            tag: "t",
            expiration: None,
            kem_ct: None,
            staff_tag_key: None, pow_bits: 0,
        })
        .unwrap();
        assert!(unwrap(&w.outer, &enc_key(&random_content_key())).is_err());
        let mut tampered = w.outer.clone();
        tampered.tags.push(vec!["x".into()]);
        assert!(unwrap(&tampered, &enc).is_err());
        let mut other_kind = w.outer.clone();
        other_kind.kind = 1;
        assert!(unwrap(&other_kind, &enc).is_err());
    }

    #[test]
    fn backup_roundtrip_and_checks() {
        let account = random_keypair();
        let ev = backup_event(&account.secret, 0, r#"{"channels":[]}"#, 1_790_000_000).unwrap();
        assert_eq!(ev.kind, KIND_BACKUP);
        assert_eq!(ev.pubkey, hex::encode(account.public));
        assert!(!ev.content.contains("channels"));
        assert_eq!(backup_open(&account.secret, 0, &ev).unwrap(), r#"{"channels":[]}"#);
        // Another account, another part number or a tampered event cannot be opened.
        assert!(backup_open(&random_keypair().secret, 0, &ev).is_err());
        assert!(backup_open(&account.secret, 1, &ev).is_err());
        let mut tampered = ev.clone();
        tampered.created_at += 1;
        assert!(backup_open(&account.secret, 0, &tampered).is_err());
        assert!(backup_event(&account.secret, 0, "", 1).is_err());
        assert!(backup_event(&account.secret, 0, &"x".repeat(MAX_BACKUP_PART_BYTES + 1), 1).is_err());
    }

    #[test]
    fn deletion_comes_from_the_items_outer_key() {
        let channel = random_keypair();
        let enc = enc_key(&random_content_key());
        let w = wrap(&WrapParams {
            signing_sk: &channel.secret, content: "{}", created_at: 1, published_at: 1,
            conv_key: &enc, tag: "t", expiration: None, kem_ct: None, staff_tag_key: None, pow_bits: 0,
        })
        .unwrap();
        let del = deletion_event(&channel.secret, &hex32(&w.inner.id).unwrap(), &w.outer.id, 2).unwrap();
        assert_eq!(del.kind, 5);
        assert_eq!(del.pubkey, w.outer.pubkey);
        assert_eq!(del.tags[0], vec!["e".to_string(), w.outer.id.clone()]);
        assert!(del.verify().unwrap());
    }

    #[test]
    fn join_packet_roundtrip_and_proof() {
        let invite = random_keypair();
        let member = member_keypair(&*random_keypair().secret, &random_keypair().public).unwrap();
        let p = seal_join(&invite.public, &member, 1_790_000_000).unwrap();
        assert!(p.sealed.starts_with("1."));
        let opened = open_join(&invite.secret, &p.sealed).unwrap();
        assert_eq!(opened.member_pk, member.public);
        assert_eq!(opened.kem_pk.unwrap(), member_kem_public(&member.secret));
        assert_eq!(opened.ts, 1_790_000_000);
        // A leave packet carries no Kyber key.
        let leave = seal_leave(&invite.public, &member, 1_790_000_001).unwrap();
        let opened = open_join(&invite.secret, &leave.sealed).unwrap();
        assert_eq!(opened.member_pk, member.public);
        assert!(opened.kem_pk.is_none());
        // Another link's key cannot open it.
        assert!(open_join(&random_keypair().secret, &p.sealed).is_err());
        assert!(open_join(&invite.secret, &p.sealed.replacen("1.", "2.", 1)).is_err());
        assert!(open_join(&invite.secret, "1.abc").is_err());
    }

    #[test]
    fn post_quantum_member_key_matches_on_both_sides() {
        let channel = random_keypair();
        let member = member_keypair(&*random_keypair().secret, &channel.public).unwrap();
        let kem_pk = member_kem_public(&member.secret);
        // Derived from the pseudonym: the same every time, nothing to store.
        assert_eq!(kem_pk, member_kem_public(&member.secret));
        assert_eq!(kem_pk.len(), 1569);

        let pq = member_encapsulate(&channel.secret, &member.public, &kem_pk).unwrap();
        assert_eq!(pq.kem_ct.len(), 1569);
        let member_side = member_decapsulate(&member.secret, &channel.public, &pq.kem_ct).unwrap();
        assert_eq!(member_side.as_bytes(), pq.conv.as_bytes());
        // Not the classic key: the Kyber secret is mixed in.
        assert_ne!(pq.conv.as_bytes(), member_conv(&channel.secret, &member.public).unwrap().as_bytes());
        // Deterministic for the creator: a welcome sent again gives the same key.
        let again = member_encapsulate(&channel.secret, &member.public, &kem_pk).unwrap();
        assert_eq!(again.kem_ct, pq.kem_ct);
        assert_eq!(again.conv.as_bytes(), pq.conv.as_bytes());
        // Another member, or another channel, cannot derive it.
        let other = member_keypair(&*random_keypair().secret, &channel.public).unwrap();
        assert_ne!(member_decapsulate(&other.secret, &channel.public, &pq.kem_ct).map(|k| *k.as_bytes()).ok(), Some(*pq.conv.as_bytes()));
        // A tampered ciphertext gives another key (implicit rejection), never this one.
        let mut bad = pq.kem_ct.clone();
        bad[100] ^= 1;
        assert_ne!(member_decapsulate(&member.secret, &channel.public, &bad).map(|k| *k.as_bytes()).ok(), Some(*pq.conv.as_bytes()));
        // Junk instead of a Kyber key is refused.
        assert!(member_encapsulate(&channel.secret, &member.public, &[8u8; 40]).is_err());
    }

    #[test]
    fn welcome_carries_the_ciphertext_and_later_items_do_not() {
        let channel = random_keypair();
        let member = member_keypair(&*random_keypair().secret, &channel.public).unwrap();
        let pq = member_encapsulate(&channel.secret, &member.public, &member_kem_public(&member.secret)).unwrap();
        let classic = member_conv(&channel.secret, &member.public).unwrap();
        let tag = member_tag(&classic, 7);
        let welcome = wrap(&WrapParams {
            signing_sk: &channel.secret, content: r#"{"t":"welcome","keys":[]}"#, created_at: 1, published_at: 1,
            conv_key: &pq.conv, tag: &tag, expiration: None, kem_ct: Some(&pq.kem_ct), staff_tag_key: None, pow_bits: 0,
        })
        .unwrap();
        assert!(welcome.outer.content.starts_with(KEM_CT_PREFIX));
        // The member finds the ciphertext, derives the key, opens the welcome.
        let ct = outer_kem_ct(&welcome.outer).unwrap().unwrap();
        let conv = member_decapsulate(&member.secret, &channel.public, &ct).unwrap();
        assert_eq!(unwrap(&welcome.outer, &conv).unwrap(), welcome.inner);
        // The classic key alone no longer opens it.
        assert!(unwrap(&welcome.outer, &classic).is_err());
        // Later items: no ciphertext, same key.
        let keys = wrap(&WrapParams {
            signing_sk: &channel.secret, content: r#"{"t":"keys","keys":[]}"#, created_at: 2, published_at: 2,
            conv_key: &pq.conv, tag: &tag, expiration: None, kem_ct: None, staff_tag_key: None, pow_bits: 0,
        })
        .unwrap();
        assert!(outer_kem_ct(&keys.outer).unwrap().is_none());
        assert_eq!(unwrap(&keys.outer, &conv).unwrap(), keys.inner);
        assert!(unwrap(&keys.outer, &classic).is_err());
        // A ciphertext swapped in by a relay breaks the outer signature.
        let mut swapped = welcome.outer.clone();
        swapped.content = swapped.content.replacen("k1:", "k1:AA", 1);
        assert!(unwrap(&swapped, &conv).is_err());
    }

    #[test]
    fn join_time_is_covered_by_the_proof() {
        // Someone holding the link's key re-seals a genuine packet with a newer time: refused.
        let invite = random_keypair();
        let member = random_keypair();
        let eph = random_keypair();
        let conv = member_conv(&eph.secret, &invite.public).unwrap();
        let kem = member_kem_public(&member.secret);
        let proof = sign_schnorr(&join_proof_digest(&invite.public, &eph.public, 100, Some(&kem)), &member.secret[..]).unwrap();
        let body = serde_json::json!({"t": "join", "member_pk": hex::encode(member.public), "ts": 999,
            "proof": hex::encode(proof), "kem_pk": B64URL.encode(&kem)}).to_string();
        let payload = nip44::encrypt_with_nonce(body.as_bytes(), &conv, &random_nonce()).unwrap();
        let sealed = format!("1.{}.{payload}", hex::encode(eph.public));
        assert!(matches!(open_join(&invite.secret, &sealed), Err(CouraError::SignatureFailed)));
        // The genuine one opens, with its time and throwaway key.
        let ok = seal_join(&invite.public, &member, 100).unwrap();
        let o = open_join(&invite.secret, &ok.sealed).unwrap();
        assert_eq!(o.ts, 100);
        assert_eq!(hex::encode(o.eph_pub), ok.sealed.split('.').nth(1).unwrap());
    }

    #[test]
    fn staff_outer_key_is_computable_by_readers_and_signs_only_for_its_owner() {
        let channel = random_keypair();
        let tk = tag_key(&random_content_key());
        let kp = staff_outer_keypair(&channel.secret, &tk, 2960).unwrap();
        // Readers get the same public key from public data.
        assert_eq!(staff_outer_pubkey(&channel.public, &tk, 2960).unwrap(), kp.public);
        // Another week, another key; unrelated to the channel key.
        assert_ne!(staff_outer_pubkey(&channel.public, &tk, 2961).unwrap(), kp.public);
        assert_ne!(kp.public, channel.public);
        // A post published with it verifies and opens as usual.
        let enc = enc_key(&random_content_key());
        let w = wrap(&WrapParams {
            signing_sk: &channel.secret, content: r#"{"t":"post","text":"hi"}"#, created_at: 1,
            published_at: 2960 * EPOCH_SECS + 5, conv_key: &enc, tag: "t", expiration: None, kem_ct: None,
            staff_tag_key: Some(&tk), pow_bits: 0,
        })
        .unwrap();
        assert_eq!(w.outer.pubkey, hex::encode(kp.public));
        assert_eq!(unwrap(&w.outer, &enc).unwrap(), w.inner);
        // Its deletion comes from the same key.
        let del = staff_deletion_event(&channel.secret, &tk, 2960, &w.outer.id, 9).unwrap();
        assert_eq!(del.pubkey, w.outer.pubkey);
        assert!(del.verify().unwrap());
        // Someone else's key gives another author: it cannot publish as the channel.
        let other = random_keypair();
        assert_ne!(staff_outer_keypair(&other.secret, &tk, 2960).unwrap().public, kp.public);
    }

    #[test]
    fn proof_of_work_reaches_its_target_and_stays_valid() {
        let channel = random_keypair();
        let enc = enc_key(&random_content_key());
        let w = wrap(&WrapParams {
            signing_sk: &channel.secret, content: "{}", created_at: 1, published_at: 1,
            conv_key: &enc, tag: "t", expiration: None, kem_ct: None, staff_tag_key: None, pow_bits: 10,
        })
        .unwrap();
        let id = hex32(&w.outer.id).unwrap();
        assert!(leading_zero_bits(&id) >= 10);
        assert!(w.outer.tags.iter().any(|t| t[0] == "nonce" && t[2] == "10"));
        assert_eq!(unwrap(&w.outer, &enc).unwrap(), w.inner);
    }

    #[test]
    fn attestation_binds_channel_member_and_generation() {
        let channel = random_keypair();
        let member = random_keypair();
        let day = 1_790_035_200;
        let att = attest(&channel.secret, &member.public, 3, day).unwrap();
        assert!(verify_attest(&channel.public, &member.public, 3, day, &att));
        // Another generation, member, channel or join day: refused.
        assert!(!verify_attest(&channel.public, &member.public, 4, day, &att));
        assert!(!verify_attest(&channel.public, &member.public, 3, day - 86_400, &att));
        assert!(!verify_attest(&channel.public, &random_keypair().public, 3, day, &att));
        assert!(!verify_attest(&random_keypair().public, &member.public, 3, day, &att));
        // Signed by anyone but the channel: refused.
        let forged = attest(&member.secret, &member.public, 3, day).unwrap();
        assert!(!verify_attest(&channel.public, &member.public, 3, day, &forged));
    }

    #[test]
    fn join_proof_cannot_be_reused_for_another_pseudonym() {
        // A packet claiming someone else's pseudonym fails: the proof is checked against it.
        let invite = random_keypair();
        let victim = random_keypair();
        let attacker = random_keypair();
        let eph = random_keypair();
        let conv = member_conv(&eph.secret, &invite.public).unwrap();
        let proof = sign_schnorr(&join_proof_digest(&invite.public, &eph.public, 5, None), &attacker.secret[..]).unwrap();
        let body = serde_json::json!({"t": "join", "member_pk": hex::encode(victim.public), "ts": 5, "proof": hex::encode(proof)}).to_string();
        let payload = nip44::encrypt_with_nonce(body.as_bytes(), &conv, &random_nonce()).unwrap();
        let sealed = format!("1.{}.{payload}", hex::encode(eph.public));
        assert!(matches!(open_join(&invite.secret, &sealed), Err(CouraError::SignatureFailed)));

        // Someone holding the link's key re-seals a genuine packet with their own Kyber key: the
        // proof no longer matches.
        let member = random_keypair();
        let eph = random_keypair();
        let conv = member_conv(&eph.secret, &invite.public).unwrap();
        let genuine = member_kem_public(&member.secret);
        let proof = sign_schnorr(&join_proof_digest(&invite.public, &eph.public, 5, Some(&genuine)), &member.secret[..]).unwrap();
        let swapped = member_kem_public(&attacker.secret);
        let body = serde_json::json!({"t": "join", "member_pk": hex::encode(member.public), "ts": 5,
            "proof": hex::encode(proof), "kem_pk": B64URL.encode(&swapped)}).to_string();
        let payload = nip44::encrypt_with_nonce(body.as_bytes(), &conv, &random_nonce()).unwrap();
        let sealed = format!("1.{}.{payload}", hex::encode(eph.public));
        assert!(matches!(open_join(&invite.secret, &sealed), Err(CouraError::SignatureFailed)));
    }

    #[test]
    fn fingerprint_format_and_stability() {
        let pk = random_keypair().public;
        let f = fingerprint(&pk);
        assert_eq!(f, fingerprint(&pk));
        assert_eq!(f.len(), 35);
        assert_eq!(f.split(' ').count(), 6);
        assert!(f.split(' ').all(|g| g.len() == 5 && g.chars().all(|c| c.is_ascii_digit())));
        assert_ne!(f, fingerprint(&random_keypair().public));
    }

    #[test]
    fn decimal_digits_known_values() {
        let mut one = [0u8; 32];
        one[31] = 1;
        assert!(decimal_digits(&one).ends_with('1'));
        let max = [0xFFu8; 32];
        assert_eq!(
            decimal_digits(&max),
            "115792089237316195423570985008687907853269984665640564039457584007913129639935"
        );
    }

    #[test]
    fn backup_keys_are_per_account_and_part() {
        let a = *random_keypair().secret;
        assert_ne!(backup_d(&a, 0), backup_d(&a, 1));
        assert_ne!(backup_d(&a, 0), backup_d(&*random_keypair().secret, 0));
        assert_eq!(backup_d(&a, 3), backup_d(&a, 3));
        assert_ne!(backup_key(&a).as_bytes(), &a);
        assert_eq!(link_key(&[4u8; 32]).as_bytes(), link_key(&[4u8; 32]).as_bytes());
    }
}
