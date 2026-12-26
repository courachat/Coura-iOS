// Nostr key management: derivation, BASE32 alias, Schnorr signatures.
//
// Bit-for-bit parity with NostrKeyManager.kt is required on three critical points (see tests):
//
//   1. Argon2id derivation from the recovery code (crypto::recovery_kdf): fixed parameters and salt, otherwise two devices
//      with the same code would get different identities.
//
//   2. Custom BASE32 encoding: alphabet ABCDEFGHJKLMNPQRSTUVWXYZ23456789 (no I/O/0/1). An alphabet
//      without ambiguous characters, the basis of the resolveAlias() anti-impersonation check in
//      NostrMessageManager.
//
//   3. generateCOURAId: SHA-256(x-only pubkey) → BASE32 → first 9 characters, formatted
//      "XXX-XXX-XXX". Any divergence breaks the alias ↔ pubkey mapping used to identify contacts.
//
// I/O: this module does NO disk access. Key storage (kvSet/kvGet in Kotlin) stays on the platform
// side, exposed to the core through the `storage::KeyValueStore` trait. Only raw bytes are handled
// here: generation, derivation, transformation.

use crate::crypto::recovery_kdf::derive_from_recovery_code;
use crate::error::{CouraError, CouraResult};

use secp256k1::{Secp256k1, SecretKey, XOnlyPublicKey};
use zeroize::Zeroize;

// Alphabets
// Two separate alphabets (see NostrKeyManager.kt):
//   - BASE32_CHARS   : encodes the pubkey hash → alias (9 characters)
//   - RECOVERY_CHARS : character source for the recovery code
// They are identical today but kept separate so one can change without breaking the other.
pub const BASE32_CHARS: &[u8; 32] = b"ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
pub const RECOVERY_CHARS: &[u8; 32] = b"ABCDEFGHJKLMNPQRSTUVWXYZ23456789";

// Recovery code generation
// 48 random characters grouped by 4 with dashes = 12 groups, i.e. 12*4 + 11 dashes = 59 visible
// characters. Matches `generateRecoveryCode()` in NostrKeyManager.kt exactly.
//
// Each index is `byte % 32`: 32 divides 256, so there is no modulo bias.
pub fn generate_recovery_code() -> String {
    use rand::RngCore;
    let mut bytes = [0u8; 48];
    rand::thread_rng().fill_bytes(&mut bytes);
    let mut raw = String::with_capacity(48);
    for b in bytes.iter() {
        let idx = (*b as usize) % RECOVERY_CHARS.len();
        raw.push(RECOVERY_CHARS[idx] as char);
    }
    // Grouped by 4 with dashes: same output as chunked(4).joinToString("-")
    let mut out = String::with_capacity(48 + 11);
    for (i, c) in raw.chars().enumerate() {
        if i > 0 && i % 4 == 0 {
            out.push('-');
        }
        out.push(c);
    }
    out
}

// Custom BASE32 encoding
// Bit-for-bit reproduction of the Kotlin encodeBase32(). MSB first: bytes are accumulated in a
// buffer (bits on the left) and consumed 5 bits at a time from the top. Final padding: if bits
// remain (< 5), shift left to complete 5 bits, then emit.
//
// For a SHA-256 input (32 bytes = 256 bits): 256 / 5 = 51 full characters + 1 remaining bit → 52
// characters in total. The 52nd comes from the final padding (buffer<<4, takes 5 bits, 4 of them
// added zeros).
pub fn encode_base32(bytes: &[u8]) -> String {
    let mut result = String::with_capacity((bytes.len() * 8 + 4) / 5);
    let mut buffer: u32 = 0;
    let mut bits_left: u32 = 0;
    for &b in bytes {
        buffer = (buffer << 8) | (b as u32);
        bits_left += 8;
        while bits_left >= 5 {
            bits_left -= 5;
            let idx = ((buffer >> bits_left) & 0x1F) as usize;
            result.push(BASE32_CHARS[idx] as char);
        }
    }
    if bits_left > 0 {
        let idx = ((buffer << (5 - bits_left)) & 0x1F) as usize;
        result.push(BASE32_CHARS[idx] as char);
    }
    result
}

// Displayed COURA ID
// Format: "XXX-XXX-XXX" (9 BASE32 characters + 2 dashes) derived from the SHA-256 of the 32-byte
// x-only public key. Same as the Kotlin generateCOURAId(). Any other client can check it
// independently by redoing the derivation from the pubkey: the basis of the anti-impersonation
// protection (see resolveAlias() in NostrMessageManager).
pub fn generate_coura_id(pubkey_x_only: &[u8; 32]) -> String {
    use sha2::{Digest, Sha256};
    let hash = Sha256::digest(pubkey_x_only);
    let b32 = encode_base32(&hash);
    // Takes the first 9 characters and formats XXX-XXX-XXX. Always ≥ 9 characters, since SHA-256 =
    // 32 bytes → 52 b32 chars.
    let bytes = b32.as_bytes();
    let mut out = String::with_capacity(11);
    out.push(bytes[0] as char);
    out.push(bytes[1] as char);
    out.push(bytes[2] as char);
    out.push('-');
    out.push(bytes[3] as char);
    out.push(bytes[4] as char);
    out.push(bytes[5] as char);
    out.push('-');
    out.push(bytes[6] as char);
    out.push(bytes[7] as char);
    out.push(bytes[8] as char);
    out
}

// Derived key pair
// Simple wrapper exposed to the bindings: privkey (32 bytes to protect), x-only hex pubkey (32
// bytes = 64 hex characters, Nostr format), and the matching COURA ID.
//
// Deliberately a plain struct: UniFFI maps it to a Kotlin data class and a Swift struct with no
// effort. On the binding side the privkey is a ByteArray/Data, and the platform is responsible for
// zeroing it after use (persisted to SQLCipher/Keychain, then wiped).
pub struct DerivedIdentity {
    pub privkey: Vec<u8>,
    pub pubkey_hex: String,
    pub coura_id: String,
}

// Entry point: derives a full identity from a code
// Exact replica of the Kotlin `generateKeysFromRecoveryCode()` and `deriveTemporaryKeyPair()`; the
// only difference between the two in Kotlin is persistence, handled outside the core.
pub fn derive_identity_from_recovery_code(code: &str) -> CouraResult<DerivedIdentity> {
    let mut privkey_arr = derive_from_recovery_code(code)?;

    // The derived key must be a valid secp256k1 secret (collision probability ~2^-128, but rejected
    // cleanly rather than panicking).
    let sk = SecretKey::from_slice(&privkey_arr).map_err(|_| {
        // Zeroize before returning, so nothing is left in memory.
        privkey_arr.zeroize();
        CouraError::InvalidKey
    })?;

    let secp = Secp256k1::new();
    let (xonly, _parity) = XOnlyPublicKey::from_keypair(&sk.keypair(&secp));
    let pubkey_bytes = xonly.serialize();
    let pubkey_hex = hex::encode(pubkey_bytes);
    let coura_id = generate_coura_id(&pubkey_bytes);

    let privkey = privkey_arr.to_vec();
    privkey_arr.zeroize();

    Ok(DerivedIdentity {
        privkey,
        pubkey_hex,
        coura_id,
    })
}

// Random identity generation (new account, without a code)
// Rust equivalent of the Kotlin `generateKeys()`. The associated recovery code MUST be generated
// separately by the caller (no mathematical link between a random key and a code; the Argon2id link
// only exists in the `derive_from_recovery_code` flow).
pub fn generate_random_identity() -> CouraResult<DerivedIdentity> {
    use rand::RngCore;
    let mut privkey_arr = [0u8; 32];
    // Defensive loop: rejects the rare case where the random value would be ≥ the curve order. ~1
    // in 2^128 in practice, but a clean rejection costs less than a silent panic on `unwrap`.
    let secp = Secp256k1::new();
    let sk = loop {
        rand::thread_rng().fill_bytes(&mut privkey_arr);
        if let Ok(sk) = SecretKey::from_slice(&privkey_arr) {
            break sk;
        }
    };

    let (xonly, _parity) = XOnlyPublicKey::from_keypair(&sk.keypair(&secp));
    let pubkey_bytes = xonly.serialize();
    let pubkey_hex = hex::encode(pubkey_bytes);
    let coura_id = generate_coura_id(&pubkey_bytes);

    let privkey = privkey_arr.to_vec();
    privkey_arr.zeroize();

    Ok(DerivedIdentity {
        privkey,
        pubkey_hex,
        coura_id,
    })
}

// NIP-01 Schnorr signature
// Signs a 32-byte hash (typically the Nostr event ID, already a SHA-256). Output: 64 bytes =
// BIP-340 Schnorr signature.
//
// Stateless: the privkey comes as a parameter; the caller handles where it comes from and zeroes it
// afterwards.
pub fn sign_schnorr(event_hash: &[u8; 32], privkey: &[u8]) -> CouraResult<[u8; 64]> {
    if privkey.len() != 32 {
        return Err(CouraError::InvalidKey);
    }
    let sk = SecretKey::from_slice(privkey)?;
    let secp = Secp256k1::new();
    let kp = sk.keypair(&secp);
    let msg = secp256k1::Message::from_digest_slice(event_hash)
        .map_err(|_| CouraError::InvalidFormat)?;
    // sign_schnorr_no_aux_rand: deterministic signature (RFC6979-like), no external randomness
    // needed. Enough for NIP-01, and keeps the RNG out of the signing path.
    let sig = secp.sign_schnorr_no_aux_rand(&msg, &kp);
    Ok(*sig.as_ref())
}

// NIP-01 Schnorr signature verification
// Mirror of the previous one. Used to validate received events (see
// NostrRelayManager.verifyRelayListSignature in Kotlin).
pub fn verify_schnorr(
    event_hash: &[u8; 32],
    signature: &[u8; 64],
    pubkey_x_only: &[u8; 32],
) -> bool {
    let Ok(msg) = secp256k1::Message::from_digest_slice(event_hash) else {
        return false;
    };
    let Ok(sig) = secp256k1::schnorr::Signature::from_slice(signature) else {
        return false;
    };
    let Ok(pk) = XOnlyPublicKey::from_slice(pubkey_x_only) else {
        return false;
    };
    let secp = Secp256k1::verification_only();
    secp.verify_schnorr(&sig, &msg, &pk).is_ok()
}

// Internal API exposed to integration tests
// Same pattern as crypto::nip44: access to individual building blocks for bit-for-bit tests. Never
// compiled into the shipped binary.
#[cfg(feature = "_test_internals")]
pub mod test_api {
    pub use super::{encode_base32, generate_coura_id};
}

#[cfg(test)]
mod tests {
    use super::*;

    // Alphabets
    #[test]
    fn base32_alphabet_matches_kotlin_constant() {
        assert_eq!(BASE32_CHARS.len(), 32);
        assert_eq!(
            std::str::from_utf8(BASE32_CHARS).unwrap(),
            "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
        );
        // Forbidden (avoid visual confusion): I, O, 0, 1. L IS present (see NostrKeyManager.kt: the
        // Kotlin/JS table keeps L; among letters that look like 1, only I is removed).
        for c in b"IO01" {
            assert!(!BASE32_CHARS.contains(c), "'{}' wrongly present", *c as char);
        }
    }

    // encode_base32: hand-checked vectors
    #[test]
    fn encode_base32_empty() {
        assert_eq!(encode_base32(&[]), "");
    }

    #[test]
    fn encode_base32_one_zero_byte() {
        // 1 byte = 8 bits → 5 bits taken (A=00000) + 3 bits left (000 << 2 = 00000 → A). Output:
        // "AA".
        assert_eq!(encode_base32(&[0x00]), "AA");
    }

    #[test]
    fn encode_base32_all_zeros() {
        // 32 zero bytes → 52 'A' characters.
        let s = encode_base32(&[0u8; 32]);
        assert_eq!(s.len(), 52);
        assert!(s.chars().all(|c| c == 'A'));
    }

    #[test]
    fn encode_base32_all_ones() {
        // 32 bytes of 0xFF → 256 bits in total. 256/5 = 51 full characters, 1 bit left. That bit is
        // 1 (low bit of the last byte). Padding: buffer = 1, shift left by (5-1)=4 → 16. Index 16
        // in "ABCDEFGHJKLMNPQRSTUVWXYZ23456789" = 'S' (A=0, B=1, C=2, D=3, E=4, F=5, G=6, H=7, J=8,
        // K=9, L=10, M=11, N=12, P=13, Q=14, R=15, S=16).
        let s = encode_base32(&[0xFFu8; 32]);
        assert_eq!(s.len(), 52);
        assert!(s[..51].chars().all(|c| c == '9'), "first 51: {}", &s[..51]);
        assert_eq!(s.chars().nth(51).unwrap(), 'S', "52nd character");
    }

    #[test]
    fn encode_base32_output_length_sha256() {
        // Typical case: SHA-256 hash → always 52 characters.
        use sha2::{Digest, Sha256};
        let pubkey = [0x42u8; 32];
        let hash = Sha256::digest(pubkey);
        let s = encode_base32(&hash);
        assert_eq!(s.len(), 52);
    }

    // generate_coura_id: format and determinism
    #[test]
    fn coura_id_format_is_xxx_xxx_xxx() {
        let pubkey = [0x01u8; 32];
        let id = generate_coura_id(&pubkey);
        assert_eq!(id.len(), 11);
        assert_eq!(id.chars().nth(3), Some('-'));
        assert_eq!(id.chars().nth(7), Some('-'));
        for (i, c) in id.chars().enumerate() {
            if i == 3 || i == 7 {
                continue;
            }
            let byte = c as u8;
            assert!(
                BASE32_CHARS.contains(&byte),
                "character '{}' outside the BASE32 alphabet",
                c
            );
        }
    }

    #[test]
    fn coura_id_deterministic() {
        let pubkey = [0x7Fu8; 32];
        assert_eq!(generate_coura_id(&pubkey), generate_coura_id(&pubkey));
    }

    #[test]
    fn coura_id_different_pubkey_different_id() {
        let mut a = [0u8; 32];
        let mut b = [0u8; 32];
        b[0] = 1;
        assert_ne!(generate_coura_id(&a), generate_coura_id(&b));
        a[31] = 1;
        assert_ne!(generate_coura_id(&a), generate_coura_id(&b));
    }

    // Derivation from a recovery code
    #[test]
    fn derive_identity_produces_valid_secp256k1_key() {
        let id = derive_identity_from_recovery_code("ABCD-EFGH-JKLM-NPQR").unwrap();
        assert_eq!(id.privkey.len(), 32);
        assert_eq!(id.pubkey_hex.len(), 64); // 32 bytes in hex
        assert_eq!(id.coura_id.len(), 11);
    }

    #[test]
    fn derive_identity_deterministic() {
        let a = derive_identity_from_recovery_code("MYCODE-1234-ABCD").unwrap();
        let b = derive_identity_from_recovery_code("mycode-1234-abcd").unwrap();
        assert_eq!(a.privkey, b.privkey);
        assert_eq!(a.pubkey_hex, b.pubkey_hex);
        assert_eq!(a.coura_id, b.coura_id);
    }

    #[test]
    fn derive_identity_different_codes_different_keys() {
        let a = derive_identity_from_recovery_code("ABCD-EFGH").unwrap();
        let b = derive_identity_from_recovery_code("ABCD-EFGJ").unwrap();
        assert_ne!(a.privkey, b.privkey);
        assert_ne!(a.pubkey_hex, b.pubkey_hex);
    }

    // Random generation
    #[test]
    fn random_identity_produces_distinct_keys() {
        let a = generate_random_identity().unwrap();
        let b = generate_random_identity().unwrap();
        assert_ne!(a.privkey, b.privkey);
        assert_ne!(a.pubkey_hex, b.pubkey_hex);
    }

    // Recovery code
    #[test]
    fn recovery_code_format() {
        let code = generate_recovery_code();
        // 48 characters + 11 dashes = 59
        assert_eq!(code.len(), 59);
        assert_eq!(code.matches('-').count(), 11);
        // Each group of 4, separated by '-'
        for group in code.split('-') {
            assert_eq!(group.len(), 4);
            for c in group.chars() {
                assert!(RECOVERY_CHARS.contains(&(c as u8)));
            }
        }
    }

    #[test]
    fn recovery_code_random_distinct() {
        let a = generate_recovery_code();
        let b = generate_recovery_code();
        // Astronomically small collision probability with 48 characters over 32 values → ~10^-72
        assert_ne!(a, b);
    }

    // Schnorr signature
    #[test]
    fn schnorr_sign_verify_roundtrip() {
        let id = generate_random_identity().unwrap();
        let event_hash = [0x42u8; 32];
        let sig = sign_schnorr(&event_hash, &id.privkey).unwrap();

        let pubkey_bytes = hex::decode(&id.pubkey_hex).unwrap();
        let mut pubkey_arr = [0u8; 32];
        pubkey_arr.copy_from_slice(&pubkey_bytes);

        assert!(verify_schnorr(&event_hash, &sig, &pubkey_arr));
    }

    #[test]
    fn schnorr_verify_rejects_wrong_pubkey() {
        let alice = generate_random_identity().unwrap();
        let bob = generate_random_identity().unwrap();
        let event_hash = [0xAAu8; 32];
        let sig = sign_schnorr(&event_hash, &alice.privkey).unwrap();

        let bob_pk_bytes = hex::decode(&bob.pubkey_hex).unwrap();
        let mut bob_pk = [0u8; 32];
        bob_pk.copy_from_slice(&bob_pk_bytes);

        assert!(!verify_schnorr(&event_hash, &sig, &bob_pk));
    }

    #[test]
    fn schnorr_verify_rejects_tampered_hash() {
        let id = generate_random_identity().unwrap();
        let event_hash = [0x11u8; 32];
        let sig = sign_schnorr(&event_hash, &id.privkey).unwrap();

        let mut tampered = event_hash;
        tampered[0] ^= 0x01;
        let pubkey_bytes = hex::decode(&id.pubkey_hex).unwrap();
        let mut pubkey_arr = [0u8; 32];
        pubkey_arr.copy_from_slice(&pubkey_bytes);
        assert!(!verify_schnorr(&tampered, &sig, &pubkey_arr));
    }

    #[test]
    fn sign_rejects_wrong_length_privkey() {
        let event_hash = [0u8; 32];
        assert!(sign_schnorr(&event_hash, &[0u8; 16]).is_err());
        assert!(sign_schnorr(&event_hash, &[0u8; 64]).is_err());
    }

    // Kotlin ↔ Rust bit-for-bit parity
    // (pubkey_hex, expected_coura_id) vectors computed by a faithful reproduction of the Kotlin
    // code (encodeBase32 + generateCOURAId). If one of these tests fails after a change, existing
    // users would no longer be recognized by other clients.
    #[test]
    fn parity_coura_id_from_kotlin_reference() {
        let cases: &[(&str, &str)] = &[
            ("0000000000000000000000000000000000000000000000000000000000000000", "N3W-HXM-R2N"),
            ("ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff", "X8M-BG7-SRQ"),
            ("4242424242424242424242424242424242424242424242424242424242424242", "JKR-PK3-FDP"),
            ("0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20", "X2S-Y2M-ZXE"),
            ("deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef", "SJA-N8D-HBC"),
            ("cafebabecafebabecafebabecafebabecafebabecafebabecafebabecafebabe", "AXK-BF5-GTR"),
        ];
        for (pubkey_hex, expected_id) in cases {
            let bytes = hex::decode(pubkey_hex).unwrap();
            let mut arr = [0u8; 32];
            arr.copy_from_slice(&bytes);
            let got = generate_coura_id(&arr);
            assert_eq!(
                got, *expected_id,
                "pubkey {} → expected {}, got {}",
                pubkey_hex, expected_id, got
            );
        }
    }

    #[test]
    fn parity_encode_base32_from_kotlin_reference() {
        let cases: &[(&str, &str)] = &[
            (
                "0000000000000000000000000000000000000000000000000000000000000000",
                "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
            ),
            (
                "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
                "999999999999999999999999999999999999999999999999999S",
            ),
            (
                "4242424242424242424242424242424242424242424242424242424242424242",
                "JKBEESUCJKBEESUCJKBEESUCJKBEESUCJKBEESUCJKBEESUCJKBA",
            ),
            (
                "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20",
                "AEBAGBAFA2DSSCJLBNGA4DSRCAJTEE2WCWMBQGA3DJPT2HJ8D6SA",
            ),
            (
                "deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef",
                "54Y57588XY9Q9ZXPZ5Z77MP879RL5RZR54Y57588XY9Q9ZXPZ5ZS",
            ),
            (
                "cafebabecafebabecafebabecafebabecafebabecafebabecafebabecafebabe",
                "3M9MXRYL947M7UZ8ZL9NX9X4Z5FR7QX83M9MXRYL947M7UZ8ZL9A",
            ),
        ];
        for (input_hex, expected_b32) in cases {
            let bytes = hex::decode(input_hex).unwrap();
            let got = encode_base32(&bytes);
            assert_eq!(
                got, *expected_b32,
                "input {}: Kotlin/Rust mismatch\n  expected={}\n  got     ={}",
                input_hex, expected_b32, got
            );
        }
    }
}
