// NIP-44 v2: Nostr end-to-end encryption.
//
// Reference spec: https://github.com/nostr-protocol/nips/blob/master/44.md
//
// Pipeline overview (encrypt):
//   1. secp256k1 ECDH(sender_priv, recipient_pub) → 32-byte shared_x (only the X coordinate is
//      kept, as the spec requires)
//   2. HKDF-Extract(salt="nip44-v2", ikm=shared_x) → conversation_key (32 bytes)
//   3. Random 32-byte nonce
//   4. HKDF-Expand(conversation_key, info=nonce, len=76) → 32-byte ChaCha20 key + 12-byte ChaCha20
//      nonce + 32-byte HMAC key
//   5. Padding: plaintext → padded (u16 BE prefix with the actual length + plaintext + zeros up to
//      the target length)
//   6. ChaCha20(key, nonce) over the padded data → ciphertext
//   7. HMAC-SHA256(hmac_key, AAD=nonce || message=ciphertext) → 32-byte mac
//   8. Payload = base64(version=0x02 || nonce || ciphertext || mac)
//
// Decryption: the exact reverse, checking the MAC in constant time BEFORE decrypting (protection
// against padding oracles).

use crate::error::{CouraError, CouraResult};
use crate::platform::SecretKey32;

use base64::{engine::general_purpose::STANDARD as B64, Engine};
use chacha20::cipher::{KeyIvInit, StreamCipher};
use chacha20::ChaCha20;
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use secp256k1::{PublicKey, Secp256k1, SecretKey as Sk};
use sha2::Sha256;
use subtle::ConstantTimeEq;
use zeroize::Zeroize;

// Spec constants
// None of them can be tuned: changing a value here would produce payloads incompatible with the
// rest of the Nostr ecosystem.

const NIP44_VERSION: u8 = 0x02;
const HKDF_SALT: &[u8] = b"nip44-v2";
const NONCE_LEN: usize = 32;
const MAC_LEN: usize = 32;
const CHACHA_KEY_LEN: usize = 32;
const CHACHA_NONCE_LEN: usize = 12;
const HMAC_KEY_LEN: usize = 32;
const EXPAND_LEN: usize = CHACHA_KEY_LEN + CHACHA_NONCE_LEN + HMAC_KEY_LEN; // 76
const MIN_PLAINTEXT_LEN: usize = 1;
const MAX_PLAINTEXT_LEN: usize = 65535;

// Entry point exposed to the bindings
// Deliberately an empty struct: NIP-44 has no persistent state. A named type on the binding side
// leaves room for a conversation_key cache (~50 µs saved per message from the same contact) or an
// injectable RNG for tests, without breaking the public API.
#[derive(Default)]
pub struct Nip44;

impl Nip44 {
    pub fn new() -> Self {
        Self
    }

    pub fn encrypt(
        &self,
        plaintext: String,
        sender_privkey_hex: String,
        recipient_pubkey_hex: String,
    ) -> CouraResult<String> {
        let sk = parse_privkey(&sender_privkey_hex)?;
        let pk = parse_xonly_pubkey(&recipient_pubkey_hex)?;
        let conv_key = conversation_key(&sk, &pk)?;

        let mut nonce = [0u8; NONCE_LEN];
        rand::RngCore::fill_bytes(&mut rand::thread_rng(), &mut nonce);

        encrypt_with_nonce(plaintext.as_bytes(), &conv_key, &nonce)
    }

    pub fn decrypt(
        &self,
        ciphertext_b64: String,
        recipient_privkey_hex: String,
        sender_pubkey_hex: String,
    ) -> CouraResult<String> {
        let sk = parse_privkey(&recipient_privkey_hex)?;
        let pk = parse_xonly_pubkey(&sender_pubkey_hex)?;
        let conv_key = conversation_key(&sk, &pk)?;

        let plaintext_bytes = decrypt_payload(&ciphertext_b64, &conv_key)?;
        String::from_utf8(plaintext_bytes).map_err(|_| CouraError::DecryptionFailed)
    }
}

// Testable internal functions
// Kept apart from the public API to:
//   - inject a fixed nonce in tests (the RNG otherwise makes encrypt non-deterministic, so not
//     checkable against vectors)
//   - let the official vectors test the conversation_key computation independently from the rest of
//     the pipeline

// secp256k1 ECDH → X coordinate only → HKDF-Extract(salt="nip44-v2"). The conversation_key does NOT
// depend on a nonce: it is a stable shared secret between two keys, reused for every message they
// exchange.
pub(crate) fn conversation_key(sk: &Sk, pk: &PublicKey) -> CouraResult<SecretKey32> {
    // secp256k1 scalar multiplication. The uncompressed result is 65 bytes (0x04 || X 32 || Y 32);
    // NIP-44 only takes X.
    let secp = Secp256k1::new();
    let shared = secp256k1::ecdh::shared_secret_point(pk, sk);
    // shared_secret_point returns [X (32), Y (32)]. Keep X.
    let mut shared_x = [0u8; 32];
    shared_x.copy_from_slice(&shared[..32]);

    let (prk, _) = Hkdf::<Sha256>::extract(Some(HKDF_SALT), &shared_x);
    let mut out = [0u8; 32];
    out.copy_from_slice(&prk);
    shared_x.zeroize();

    // Drops the secp context explicitly, releasing its table.
    drop(secp);

    Ok(SecretKey32(out))
}

// Derives the 3 message subkeys from conversation_key + nonce. No value stays on the heap longer
// than needed.
fn derive_message_keys(
    conv_key: &SecretKey32,
    nonce: &[u8; NONCE_LEN],
) -> ([u8; CHACHA_KEY_LEN], [u8; CHACHA_NONCE_LEN], [u8; HMAC_KEY_LEN]) {
    let hk = Hkdf::<Sha256>::from_prk(conv_key.as_bytes()).expect("valid 32-byte PRK");
    let mut expanded = [0u8; EXPAND_LEN];
    hk.expand(nonce, &mut expanded)
        .expect("EXPAND_LEN <= 255*HashLen, guaranteed by the spec");

    let mut cc_key = [0u8; CHACHA_KEY_LEN];
    let mut cc_nonce = [0u8; CHACHA_NONCE_LEN];
    let mut mac_key = [0u8; HMAC_KEY_LEN];
    cc_key.copy_from_slice(&expanded[0..32]);
    cc_nonce.copy_from_slice(&expanded[32..44]);
    mac_key.copy_from_slice(&expanded[44..76]);
    expanded.zeroize();

    (cc_key, cc_nonce, mac_key)
}

// Padding target length per the NIP-44 spec. Purpose: hide the exact message size (defense against
// traffic analysis). Small messages are rounded up to 32 bytes; beyond that, to a multiple of a
// "chunk" that grows logarithmically.
//
// Official algorithm (NIP-44 spec, "Encryption" section):
//   if len <= 32              → 32
//   nextpower = 1 << (log2(len-1) + 1)   ← next power of 2 above len-1
//   chunk = 32 if nextpower <= 256 else nextpower/8
//   padded = chunk * ((len-1)/chunk + 1)
fn calc_padded_len(unpadded_len: usize) -> usize {
    if unpadded_len <= 32 {
        return 32;
    }
    // integer log2(len-1)+1 = position of the high bit of (len-1), +1
    let next_power = 1usize << ((usize::BITS - (unpadded_len - 1).leading_zeros()) as usize);
    let chunk = if next_power <= 256 { 32 } else { next_power / 8 };
    chunk * ((unpadded_len - 1) / chunk + 1)
}

// Formats the plaintext with a length prefix + zero padding. Wire format: [len_u16_be || plaintext
// || zeros].
fn pad(plaintext: &[u8]) -> CouraResult<Vec<u8>> {
    let len = plaintext.len();
    if !(MIN_PLAINTEXT_LEN..=MAX_PLAINTEXT_LEN).contains(&len) {
        return Err(CouraError::InvalidFormat);
    }
    let padded_len = calc_padded_len(len);
    let mut out = Vec::with_capacity(2 + padded_len);
    out.extend_from_slice(&(len as u16).to_be_bytes());
    out.extend_from_slice(plaintext);
    out.resize(2 + padded_len, 0);
    Ok(out)
}

// Removes the padding by reading the u16 prefix and checking that the declared length is consistent
// with the total buffer length (an attacker changing only the prefix → rejected).
fn unpad(padded: &[u8]) -> CouraResult<Vec<u8>> {
    if padded.len() < 2 {
        return Err(CouraError::InvalidCiphertext);
    }
    let declared = u16::from_be_bytes([padded[0], padded[1]]) as usize;
    if declared < MIN_PLAINTEXT_LEN || declared > MAX_PLAINTEXT_LEN {
        return Err(CouraError::InvalidCiphertext);
    }
    let expected_total = 2 + calc_padded_len(declared);
    if padded.len() != expected_total {
        return Err(CouraError::InvalidCiphertext);
    }
    Ok(padded[2..2 + declared].to_vec())
}

// Testable version: takes the nonce as a parameter to compare with the official vectors. The public
// API draws the nonce from a secure RNG.
pub(crate) fn encrypt_with_nonce(
    plaintext: &[u8],
    conv_key: &SecretKey32,
    nonce: &[u8; NONCE_LEN],
) -> CouraResult<String> {
    let (mut cc_key, mut cc_nonce, mut mac_key) = derive_message_keys(conv_key, nonce);

    let padded = pad(plaintext)?;
    let mut ciphertext = padded;
    let mut cipher = ChaCha20::new(&cc_key.into(), &cc_nonce.into());
    cipher.apply_keystream(&mut ciphertext);

    // MAC computed over nonce (AAD) || ciphertext, as the spec requires.
    let mut mac = <Hmac<Sha256> as Mac>::new_from_slice(&mac_key)
        .expect("HMAC-SHA256 accepts any key");
    mac.update(nonce);
    mac.update(&ciphertext);
    let mac_bytes = mac.finalize().into_bytes();

    cc_key.zeroize();
    cc_nonce.zeroize();
    mac_key.zeroize();

    // Wire payload: version || nonce || ciphertext || mac
    let mut payload = Vec::with_capacity(1 + NONCE_LEN + ciphertext.len() + MAC_LEN);
    payload.push(NIP44_VERSION);
    payload.extend_from_slice(nonce);
    payload.extend_from_slice(&ciphertext);
    payload.extend_from_slice(&mac_bytes);

    Ok(B64.encode(&payload))
}

pub(crate) fn decrypt_payload(b64: &str, conv_key: &SecretKey32) -> CouraResult<Vec<u8>> {
    let payload = B64.decode(b64.as_bytes())?;

    // Length bounds: version + nonce + at least 32 bytes of ciphertext (the smallest possible
    // padding) + 2-byte prefix + mac = 1 + 32 + 34 + 32 = 99 minimum.
    if payload.len() < 1 + NONCE_LEN + 34 + MAC_LEN {
        return Err(CouraError::InvalidCiphertext);
    }
    if payload[0] != NIP44_VERSION {
        return Err(CouraError::InvalidCiphertext);
    }

    let nonce_start = 1;
    let ct_start = nonce_start + NONCE_LEN;
    let mac_start = payload.len() - MAC_LEN;
    if mac_start <= ct_start {
        return Err(CouraError::InvalidCiphertext);
    }

    let mut nonce = [0u8; NONCE_LEN];
    nonce.copy_from_slice(&payload[nonce_start..ct_start]);
    let ciphertext = &payload[ct_start..mac_start];
    let mac_recv = &payload[mac_start..];

    let (mut cc_key, mut cc_nonce, mut mac_key) = derive_message_keys(conv_key, &nonce);

    // MAC checked BEFORE decryption, in constant time (subtle). Otherwise an attacker could craft
    // modified ciphertexts and measure the rejection time to guess the plaintext structure (padding
    // oracle). The order matters: never decrypt before authenticating.
    let mut mac_calc = <Hmac<Sha256> as Mac>::new_from_slice(&mac_key)
        .expect("HMAC-SHA256 accepts any key");
    mac_calc.update(&nonce);
    mac_calc.update(ciphertext);
    let mac_expected = mac_calc.finalize().into_bytes();

    if mac_expected.ct_eq(mac_recv).unwrap_u8() == 0 {
        cc_key.zeroize();
        cc_nonce.zeroize();
        mac_key.zeroize();
        return Err(CouraError::DecryptionFailed);
    }

    let mut decrypted = ciphertext.to_vec();
    let mut cipher = ChaCha20::new(&cc_key.into(), &cc_nonce.into());
    cipher.apply_keystream(&mut decrypted);

    cc_key.zeroize();
    cc_nonce.zeroize();
    mac_key.zeroize();

    unpad(&decrypted)
}

// Internal API exposed to integration tests
// The official NIP-44 v2 vectors test each building block individually (conversation_key alone,
// message keys, calc_padded_len, encrypt with a fixed nonce, decrypt). They live in
// tests/nip44_official_vectors.rs and need access to the internal functions.
//
// This module is feature-gated: in a normal build (the one bundled in the Android app) nothing is
// exposed, and the public API is limited to Nip44::encrypt/decrypt. Only `cargo test --features
// _test_internals` (which cargo test enables automatically through required-features) makes these
// functions reachable.
#[cfg(feature = "_test_internals")]
pub mod test_api {
    use super::*;

    pub fn conversation_key_bytes(sk_hex: &str, pk_hex: &str) -> CouraResult<[u8; 32]> {
        let sk = parse_privkey(sk_hex)?;
        let pk = parse_xonly_pubkey(pk_hex)?;
        let ck = conversation_key(&sk, &pk)?;
        Ok(*ck.as_bytes())
    }

    pub fn message_keys(
        conv_key_hex: &str,
        nonce_hex: &str,
    ) -> CouraResult<([u8; 32], [u8; 12], [u8; 32])> {
        let ck_bytes = hex::decode(conv_key_hex.trim())?;
        if ck_bytes.len() != 32 {
            return Err(CouraError::InvalidKey);
        }
        let nonce_bytes = hex::decode(nonce_hex.trim())?;
        if nonce_bytes.len() != NONCE_LEN {
            return Err(CouraError::InvalidFormat);
        }
        let mut ck = [0u8; 32];
        ck.copy_from_slice(&ck_bytes);
        let ck = SecretKey32(ck);
        let mut nonce = [0u8; NONCE_LEN];
        nonce.copy_from_slice(&nonce_bytes);
        Ok(derive_message_keys(&ck, &nonce))
    }

    pub fn padded_len(unpadded_len: usize) -> usize {
        calc_padded_len(unpadded_len)
    }

    pub fn encrypt_deterministic(
        plaintext: &str,
        conv_key_hex: &str,
        nonce_hex: &str,
    ) -> CouraResult<String> {
        let ck_bytes = hex::decode(conv_key_hex.trim())?;
        if ck_bytes.len() != 32 {
            return Err(CouraError::InvalidKey);
        }
        let nonce_bytes = hex::decode(nonce_hex.trim())?;
        if nonce_bytes.len() != NONCE_LEN {
            return Err(CouraError::InvalidFormat);
        }
        let mut ck = [0u8; 32];
        ck.copy_from_slice(&ck_bytes);
        let ck = SecretKey32(ck);
        let mut nonce = [0u8; NONCE_LEN];
        nonce.copy_from_slice(&nonce_bytes);
        encrypt_with_nonce(plaintext.as_bytes(), &ck, &nonce)
    }

    pub fn decrypt_with_conv_key(payload_b64: &str, conv_key_hex: &str) -> CouraResult<String> {
        let ck_bytes = hex::decode(conv_key_hex.trim())?;
        if ck_bytes.len() != 32 {
            return Err(CouraError::InvalidKey);
        }
        let mut ck = [0u8; 32];
        ck.copy_from_slice(&ck_bytes);
        let ck = SecretKey32(ck);
        let bytes = decrypt_payload(payload_b64, &ck)?;
        String::from_utf8(bytes).map_err(|_| CouraError::DecryptionFailed)
    }
}

// Hex parsers
// Nostr uses the x-only pubkey (32 bytes = X coordinate only). A full secp256k1 PublicKey is
// rebuilt by prefixing 0x02 (even parity): the BIP-340 convention used by NIP-01/NIP-44.

pub(crate) fn parse_privkey(hex_str: &str) -> CouraResult<Sk> {
    let bytes = hex::decode(hex_str.trim())?;
    if bytes.len() != 32 {
        return Err(CouraError::InvalidKey);
    }
    Ok(Sk::from_slice(&bytes)?)
}

pub(crate) fn parse_xonly_pubkey(hex_str: &str) -> CouraResult<PublicKey> {
    let bytes = hex::decode(hex_str.trim())?;
    if bytes.len() != 32 {
        return Err(CouraError::InvalidKey);
    }
    let mut compressed = [0u8; 33];
    compressed[0] = 0x02;
    compressed[1..].copy_from_slice(&bytes);
    Ok(PublicKey::from_slice(&compressed)?)
}

// Tests
// Building blocks (padding, target length) and round trips (encrypt → decrypt on random data). The
// official vectors are in tests/nip44_official_vectors.rs.

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn padded_len_values() {
        // Values taken directly from the NIP-44 spec, "Padding" section.
        assert_eq!(calc_padded_len(1), 32);
        assert_eq!(calc_padded_len(32), 32);
        assert_eq!(calc_padded_len(33), 64);
        assert_eq!(calc_padded_len(100), 128);
        assert_eq!(calc_padded_len(320), 320);
        assert_eq!(calc_padded_len(383), 384);
        assert_eq!(calc_padded_len(384), 384);
        assert_eq!(calc_padded_len(400), 448);
    }

    #[test]
    fn pad_unpad_roundtrip() {
        for len in [1usize, 16, 32, 33, 100, 500, 1024] {
            let plaintext: Vec<u8> = (0..len).map(|i| (i % 256) as u8).collect();
            let padded = pad(&plaintext).unwrap();
            assert_eq!(padded.len(), 2 + calc_padded_len(len));
            let recovered = unpad(&padded).unwrap();
            assert_eq!(recovered, plaintext);
        }
    }

    #[test]
    fn unpad_rejects_bad_length_prefix() {
        // The prefix declares 100 bytes but the buffer only holds 32 (the size of a minimal
        // padding). Must be rejected.
        let mut bogus = vec![0u8; 2 + 32];
        bogus[0..2].copy_from_slice(&(100u16).to_be_bytes());
        assert!(matches!(unpad(&bogus), Err(CouraError::InvalidCiphertext)));
    }

    #[test]
    fn unpad_rejects_zero_length() {
        let mut bogus = vec![0u8; 2 + 32];
        bogus[0..2].copy_from_slice(&(0u16).to_be_bytes());
        assert!(matches!(unpad(&bogus), Err(CouraError::InvalidCiphertext)));
    }

    // Fundamental ECDH property: Alice(sk_a, pk_b) == Bob(sk_b, pk_a). Bob can only decrypt a
    // message Alice encrypted because both derive the same conversation_key from their respective
    // key pairs.
    #[test]
    fn conversation_key_is_symmetric() {
        let secp = Secp256k1::new();
        let (sk_a, pk_a) = secp.generate_keypair(&mut rand::thread_rng());
        let (sk_b, pk_b) = secp.generate_keypair(&mut rand::thread_rng());

        let conv_alice_view = conversation_key(&sk_a, &pk_b).unwrap();
        let conv_bob_view = conversation_key(&sk_b, &pk_a).unwrap();

        assert_eq!(conv_alice_view.as_bytes(), conv_bob_view.as_bytes());
    }

    #[test]
    fn end_to_end_roundtrip_random() {
        let secp = Secp256k1::new();
        let (sk_a, pk_a) = secp.generate_keypair(&mut rand::thread_rng());
        let (sk_b, pk_b) = secp.generate_keypair(&mut rand::thread_rng());

        let alice_priv = hex::encode(sk_a.secret_bytes());
        let bob_priv = hex::encode(sk_b.secret_bytes());
        let alice_pub_xonly = hex::encode(&pk_a.serialize()[1..]);
        let bob_pub_xonly = hex::encode(&pk_b.serialize()[1..]);

        let cipher = Nip44::new();

        for msg in [
            "hello world",
            "message court",
            &"pad boundary check ".repeat(20),
            &"long message ".repeat(500),
        ] {
            let ct = cipher
                .encrypt(msg.to_string(), alice_priv.clone(), bob_pub_xonly.clone())
                .unwrap();
            let pt = cipher
                .decrypt(ct, bob_priv.clone(), alice_pub_xonly.clone())
                .unwrap();
            assert_eq!(pt, msg);
        }
    }

    #[test]
    fn decrypt_rejects_tampered_mac() {
        let secp = Secp256k1::new();
        let (sk_a, pk_a) = secp.generate_keypair(&mut rand::thread_rng());
        let (sk_b, pk_b) = secp.generate_keypair(&mut rand::thread_rng());

        let cipher = Nip44::new();
        let ct = cipher
            .encrypt(
                "message authentique".into(),
                hex::encode(sk_a.secret_bytes()),
                hex::encode(&pk_b.serialize()[1..]),
            )
            .unwrap();

        // Flip the last bit (inside the MAC).
        let mut raw = B64.decode(ct.as_bytes()).unwrap();
        let last = raw.len() - 1;
        raw[last] ^= 0x01;
        let tampered = B64.encode(&raw);

        let result = cipher.decrypt(
            tampered,
            hex::encode(sk_b.secret_bytes()),
            hex::encode(&pk_a.serialize()[1..]),
        );
        assert!(matches!(result, Err(CouraError::DecryptionFailed)));
    }

    #[test]
    fn decrypt_rejects_wrong_version() {
        let secp = Secp256k1::new();
        let (sk_a, pk_a) = secp.generate_keypair(&mut rand::thread_rng());
        let (sk_b, pk_b) = secp.generate_keypair(&mut rand::thread_rng());

        let cipher = Nip44::new();
        let ct = cipher
            .encrypt(
                "test".into(),
                hex::encode(sk_a.secret_bytes()),
                hex::encode(&pk_b.serialize()[1..]),
            )
            .unwrap();

        let mut raw = B64.decode(ct.as_bytes()).unwrap();
        raw[0] = 0x01; // NIP-44 version v1 (obsolete, never accepted)
        let bad = B64.encode(&raw);

        let result = cipher.decrypt(
            bad,
            hex::encode(sk_b.secret_bytes()),
            hex::encode(&pk_a.serialize()[1..]),
        );
        assert!(matches!(result, Err(CouraError::InvalidCiphertext)));
    }
}
