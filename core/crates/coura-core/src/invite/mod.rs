// Link invitations: connecting two people without going through the directory or exchanging a COURA
// id.
//
// Flow:
//   1. The inviter generates a throwaway secp256k1 key pair. The link only holds the public key,
//      prefixed with a version number.
//   2. The scanner seals its packet with NIP-44 to that key, from a throwaway sending key, and
//      publishes it under the rendezvous tag.
//   3. The inviter opens the packet. Both sides then share the NIP-44 conversation key
//      (`reply_secret`): it encrypts the inviter's response, published under a response tag
//      specific to this scanner.
//   4. Once the Signal session is set up, messages travel under tags derived from the session's
//      `channel_secret` and renewed every period, so a relay cannot follow a conversation over
//      time.
//
// This module only handles the crypto and the encoding. The packet content (Signal bundle, display
// name) is opaque here, and transport is the platform's job.

use crate::crypto::nip44;
use crate::error::{CouraError, CouraResult};
use crate::platform::SecretKey32;
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64URL, Engine};
use hmac::{Hmac, Mac};
use rand::RngCore;
use secp256k1::{Secp256k1, SecretKey, XOnlyPublicKey};
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

type HmacSha256 = Hmac<Sha256>;

pub const INVITE_VERSION: u8 = 1;
pub const LINK_PREFIX: &str = "coura://invite/";

// Length of a tag period for link conversations. One week keeps the subscription filter short (a
// few tags per conversation for a 30-day window) while limiting what a relay can link together.
pub const CONV_EPOCH_SECS: u64 = 7 * 24 * 3600;

// Maximum number of tags returned for a subscription, whatever the requested window.
pub const MAX_CONV_TAGS: usize = 16;

const RENDEZVOUS_DOMAIN: &[u8] = b"COURA-INVITE-RENDEZVOUS-V1";
const REPLY_DOMAIN: &[u8] = b"COURA-INVITE-REPLY-V1";
const CONV_TAG_DOMAIN: &[u8] = b"COURA-LINK-CONV-TAG-V1";
const SEALED_VERSION: &str = "1";

// Inviter side generation

pub struct InviteInit {
    // Throwaway private key: keep it encrypted while the invitation is pending, then erase it after
    // the first accepted connection.
    pub eph_priv: Zeroizing<[u8; 32]>,
    pub eph_pub: [u8; 32],
    pub token: String,
    pub link: String,
    pub channel_tag: String,
}

pub fn generate() -> InviteInit {
    let (eph_priv, eph_pub) = random_keypair();
    let token = encode_token(&eph_pub);
    InviteInit {
        eph_priv,
        eph_pub,
        link: format!("{LINK_PREFIX}{token}"),
        token,
        channel_tag: rendezvous_tag(&eph_pub),
    }
}

// Link reading, scanner side

// Accepts the full link or the token alone. Rejects any unknown version and any key that is not a
// valid curve point.
pub fn parse(link_or_token: &str) -> CouraResult<[u8; 32]> {
    let trimmed = link_or_token.trim();
    let token = trimmed.strip_prefix(LINK_PREFIX).unwrap_or(trimmed);
    let raw = B64URL.decode(token.as_bytes())?;
    if raw.len() != 33 {
        return Err(CouraError::InvalidFormat);
    }
    if raw[0] != INVITE_VERSION {
        return Err(CouraError::InvalidFormat);
    }
    let mut eph_pub = [0u8; 32];
    eph_pub.copy_from_slice(&raw[1..]);
    nip44::parse_xonly_pubkey(&hex::encode(eph_pub))?;
    Ok(eph_pub)
}

pub fn encode_token(eph_pub: &[u8; 32]) -> String {
    let mut raw = Vec::with_capacity(33);
    raw.push(INVITE_VERSION);
    raw.extend_from_slice(eph_pub);
    B64URL.encode(raw)
}

// Tag under which the scanner publishes its packet. Hashed so the relay never sees the link key
// itself.
pub fn rendezvous_tag(eph_pub: &[u8; 32]) -> String {
    let mut h = Sha256::new();
    h.update(RENDEZVOUS_DOMAIN);
    h.update(eph_pub);
    hex::encode(h.finalize())
}

// Scanner packet

pub struct Sealed {
    // Format: "1.<throwaway sending key hex>.<NIP-44 payload>"
    pub sealed: String,
    pub reply_secret: SecretKey32,
}

// The payload must be between 1 and 65535 bytes (NIP-44 limits).
pub fn seal(eph_pub: &[u8; 32], payload: &[u8]) -> CouraResult<Sealed> {
    let recipient = nip44::parse_xonly_pubkey(&hex::encode(eph_pub))?;
    let (sender_priv, sender_pub) = random_keypair();
    let sender_sk = SecretKey::from_slice(sender_priv.as_ref())?;
    let conv = nip44::conversation_key(&sender_sk, &recipient)?;
    let body = nip44::encrypt_with_nonce(payload, &conv, &random_nonce())?;
    Ok(Sealed {
        sealed: format!("{SEALED_VERSION}.{}.{body}", hex::encode(sender_pub)),
        reply_secret: SecretKey32(conv.0),
    })
}

pub struct Opened {
    pub payload: Vec<u8>,
    pub reply_secret: SecretKey32,
}

pub fn open(eph_priv: &[u8; 32], sealed: &str) -> CouraResult<Opened> {
    let mut parts = sealed.trim().splitn(3, '.');
    let (version, sender_hex, body) = match (parts.next(), parts.next(), parts.next()) {
        (Some(v), Some(s), Some(b)) => (v, s, b),
        _ => return Err(CouraError::InvalidFormat),
    };
    if version != SEALED_VERSION {
        return Err(CouraError::InvalidFormat);
    }
    let sender = nip44::parse_xonly_pubkey(sender_hex)?;
    let sk = SecretKey::from_slice(eph_priv)?;
    let conv = nip44::conversation_key(&sk, &sender)?;
    let payload = nip44::decrypt_payload(body, &conv)?;
    Ok(Opened {
        payload,
        reply_secret: SecretKey32(conv.0),
    })
}

// Inviter response

pub fn reply_seal(reply_secret: &SecretKey32, payload: &[u8]) -> CouraResult<String> {
    let body = nip44::encrypt_with_nonce(payload, reply_secret, &random_nonce())?;
    Ok(format!("{SEALED_VERSION}.{body}"))
}

pub fn reply_open(reply_secret: &SecretKey32, sealed: &str) -> CouraResult<Vec<u8>> {
    let body = sealed
        .trim()
        .strip_prefix(SEALED_VERSION)
        .and_then(|rest| rest.strip_prefix('.'))
        .ok_or(CouraError::InvalidFormat)?;
    nip44::decrypt_payload(body, reply_secret)
}

// Response tag, known only to the inviter and this scanner.
pub fn reply_tag(reply_secret: &SecretKey32) -> String {
    hmac_hex(reply_secret.as_bytes(), &[REPLY_DOMAIN])
}

// Permanent channel

pub fn epoch_of(now_secs: u64) -> u64 {
    now_secs / CONV_EPOCH_SECS
}

pub fn conv_tag(channel_secret: &[u8; 32], epoch: u64) -> String {
    hmac_hex(channel_secret, &[CONV_TAG_DOMAIN, &epoch.to_be_bytes()])
}

// Tags to watch: from the period covering `now - lookback` up to the next period (tolerates a
// sender clock slightly ahead). Newest first, at most MAX_CONV_TAGS.
pub fn conv_tags(channel_secret: &[u8; 32], now_secs: u64, lookback_secs: u64) -> Vec<String> {
    let newest = epoch_of(now_secs) + 1;
    let oldest = epoch_of(now_secs.saturating_sub(lookback_secs));
    (oldest..=newest)
        .rev()
        .take(MAX_CONV_TAGS)
        .map(|e| conv_tag(channel_secret, e))
        .collect()
}

// Utilities

fn random_keypair() -> (Zeroizing<[u8; 32]>, [u8; 32]) {
    let secp = Secp256k1::new();
    let mut bytes = Zeroizing::new([0u8; 32]);
    let sk = loop {
        rand::thread_rng().fill_bytes(bytes.as_mut());
        if let Ok(sk) = SecretKey::from_slice(bytes.as_ref()) {
            break sk;
        }
    };
    let (xonly, _) = XOnlyPublicKey::from_keypair(&sk.keypair(&secp));
    (bytes, xonly.serialize())
}

fn random_nonce() -> [u8; 32] {
    let mut nonce = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut nonce);
    nonce
}

fn hmac_hex(key: &[u8], parts: &[&[u8]]) -> String {
    let mut mac = HmacSha256::new_from_slice(key).expect("HMAC accepts any key size");
    for p in parts {
        mac.update(p);
    }
    hex::encode(mac.finalize().into_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn priv_array(init: &InviteInit) -> [u8; 32] {
        *init.eph_priv
    }

    #[test]
    fn link_roundtrip() {
        let inv = generate();
        assert!(inv.link.starts_with(LINK_PREFIX));
        assert_eq!(inv.token.len(), 44);
        assert_eq!(parse(&inv.link).unwrap(), inv.eph_pub);
        assert_eq!(parse(&inv.token).unwrap(), inv.eph_pub);
        assert_eq!(parse(&format!("  {}\n", inv.link)).unwrap(), inv.eph_pub);
        assert_eq!(rendezvous_tag(&parse(&inv.link).unwrap()), inv.channel_tag);
    }

    #[test]
    fn parse_rejects_bad_tokens() {
        let inv = generate();
        let mut raw = vec![2u8];
        raw.extend_from_slice(&inv.eph_pub);
        assert!(parse(&B64URL.encode(&raw)).is_err(), "unknown version");
        assert!(parse(&B64URL.encode(&inv.eph_pub)).is_err(), "length");
        let mut off_curve = vec![INVITE_VERSION];
        off_curve.extend_from_slice(&[0xFF; 32]);
        assert!(parse(&B64URL.encode(&off_curve)).is_err(), "point off the curve");
        assert!(parse("coura://invite/!!!").is_err());
        assert!(parse("").is_err());
    }

    #[test]
    fn channel_tag_is_not_the_key() {
        let inv = generate();
        assert_eq!(inv.channel_tag.len(), 64);
        assert!(!inv.channel_tag.contains(&hex::encode(inv.eph_pub)));
        assert_ne!(inv.channel_tag, generate().channel_tag);
    }

    #[test]
    fn seal_open_and_reply() {
        let inv = generate();
        let bob = seal(&inv.eph_pub, b"Bob's bundle").unwrap();
        let alice = open(&priv_array(&inv), &bob.sealed).unwrap();
        assert_eq!(alice.payload, b"Bob's bundle");
        assert_eq!(alice.reply_secret.as_bytes(), bob.reply_secret.as_bytes());
        assert_eq!(reply_tag(&alice.reply_secret), reply_tag(&bob.reply_secret));

        let answer = reply_seal(&alice.reply_secret, b"SIG2.3...").unwrap();
        assert_eq!(reply_open(&bob.reply_secret, &answer).unwrap(), b"SIG2.3...");
    }

    #[test]
    fn open_fails_with_other_key_or_tampering() {
        let inv = generate();
        let other = generate();
        let bob = seal(&inv.eph_pub, b"payload").unwrap();
        assert!(open(&priv_array(&other), &bob.sealed).is_err());

        let mut tampered = bob.sealed.clone();
        let last = tampered.pop().unwrap();
        tampered.push(if last == 'A' { 'B' } else { 'A' });
        assert!(open(&priv_array(&inv), &tampered).is_err());

        assert!(open(&priv_array(&inv), &bob.sealed.replacen("1.", "2.", 1)).is_err());
        assert!(open(&priv_array(&inv), "1.abc").is_err());
    }

    #[test]
    fn each_scanner_gets_its_own_reply_channel() {
        let inv = generate();
        let s1 = seal(&inv.eph_pub, b"one").unwrap();
        let s2 = seal(&inv.eph_pub, b"two").unwrap();
        assert_ne!(reply_tag(&s1.reply_secret), reply_tag(&s2.reply_secret));
        let answer = reply_seal(&s1.reply_secret, b"for one").unwrap();
        assert!(reply_open(&s2.reply_secret, &answer).is_err());
    }

    #[test]
    fn empty_payload_is_rejected() {
        let inv = generate();
        assert!(seal(&inv.eph_pub, b"").is_err());
    }

    #[test]
    fn conv_tags_rotate_by_epoch() {
        let secret = [7u8; 32];
        let now = 1_750_000_000u64;
        let e = epoch_of(now);
        assert_eq!(conv_tag(&secret, e), conv_tag(&secret, epoch_of(now + 60)));
        assert_ne!(conv_tag(&secret, e), conv_tag(&secret, e + 1));
        assert_ne!(conv_tag(&secret, e), conv_tag(&[8u8; 32], e));

        let tags = conv_tags(&secret, now, 30 * 24 * 3600);
        assert_eq!(tags[0], conv_tag(&secret, e + 1));
        assert!(tags.contains(&conv_tag(&secret, e)));
        assert!(tags.contains(&conv_tag(&secret, epoch_of(now - 30 * 24 * 3600))));
        assert!(tags.len() <= 7);

        assert_eq!(conv_tags(&secret, now, u64::MAX).len(), MAX_CONV_TAGS);
    }
}
