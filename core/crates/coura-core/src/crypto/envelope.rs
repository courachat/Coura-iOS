// Post-quantum gift-wrap envelope (CRYPTO_SPEC §5.5).
//
// The outer layer of a NIP-59 gift wrap hides who sent a message: it is encrypted from a
// throwaway key to the recipient, with NIP-44. Its key comes from a secp256k1 exchange, so a relay
// recording traffic today could, with a future quantum computer, open it and read the seal inside,
// hence the sender (never the message itself, which is a Signal ciphertext). Here the outer layer
// can also mix in a Kyber-1024 secret (libsignal's implementation) encapsulated to the recipient's
// envelope key, which each account publishes signed with its prekey bundle:
//
//   content = "k1:" ‖ base64url(kem_ct) ‖ ":" ‖ NIP-44 payload
//   key     = HKDF-SHA256(salt "coura-envelope-v1",
//                         ikm  NIP-44 conversation key ‖ kem_ss,
//                         info "COURA-ENVELOPE-PQ-V1" ‖ SHA256(kem_ct) ‖ SHA256(kem_pk))
//
// Without the "k1:" prefix the content is plain NIP-44, read as before.

use crate::crypto::nip44;
use crate::error::{CouraError, CouraResult};
use crate::platform::SecretKey32;
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64URL, Engine};
use hkdf::Hkdf;
use rand::RngCore;
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

const HKDF_SALT: &[u8] = b"coura-envelope-v1";
const INFO_KEM: &[u8] = b"COURA-ENVELOPE-KEM-V1";
const INFO_PQ: &[u8] = b"COURA-ENVELOPE-PQ-V1";
const PREFIX: &str = "k1:";

fn hkdf32(ikm: &[u8], info: &[&[u8]]) -> SecretKey32 {
    let hk = Hkdf::<Sha256>::new(Some(HKDF_SALT), ikm);
    let mut out = SecretKey32::zero();
    hk.expand(&info.concat(), &mut out.0).expect("32 bytes is a valid HKDF-SHA256 length");
    out
}

// The account's envelope key pair, derived from its secret key: nothing to store, and it comes
// back with the account on recovery.
fn kem_keypair(account_sk: &[u8; 32]) -> libsignal_protocol::kem::KeyPair {
    use rand09::SeedableRng as _;
    let seed = hkdf32(account_sk, &[INFO_KEM]);
    let mut rng = rand_chacha09::ChaCha20Rng::from_seed(seed.0);
    libsignal_protocol::kem::KeyPair::generate(libsignal_protocol::kem::KeyType::Kyber1024, &mut rng)
}

// Published (signed) with the prekey bundle.
pub fn kem_public(account_sk: &[u8; 32]) -> Vec<u8> {
    kem_keypair(account_sk).public_key.serialize().to_vec()
}

fn combine(classic: &SecretKey32, ss: &[u8], ct: &[u8], kem_pk: &[u8]) -> SecretKey32 {
    let mut ikm = Zeroizing::new(Vec::with_capacity(32 + ss.len()));
    ikm.extend_from_slice(classic.as_bytes());
    ikm.extend_from_slice(ss);
    let ct_hash: [u8; 32] = Sha256::digest(ct).into();
    let pk_hash: [u8; 32] = Sha256::digest(kem_pk).into();
    hkdf32(&ikm, &[INFO_PQ, &ct_hash, &pk_hash])
}

fn random_nonce() -> [u8; 32] {
    let mut n = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut n);
    n
}

// Encrypts from `sender_sk` (the wrap's throwaway key) to `recipient_pk`; hybrid when the
// recipient's envelope key is given, plain NIP-44 otherwise.
pub fn encrypt(plaintext: &[u8], sender_sk: &[u8; 32], recipient_pk_hex: &str, kem_pk: Option<&[u8]>) -> CouraResult<String> {
    let sk = secp256k1::SecretKey::from_slice(sender_sk)?;
    let pk = nip44::parse_xonly_pubkey(recipient_pk_hex)?;
    let classic = nip44::conversation_key(&sk, &pk)?;
    match kem_pk {
        None => nip44::encrypt_with_nonce(plaintext, &classic, &random_nonce()),
        Some(kem_pk) => {
            use rand09::TryRngCore as _;
            let kpk = libsignal_protocol::kem::PublicKey::deserialize(kem_pk).map_err(|_| CouraError::InvalidKey)?;
            if kpk.key_type() != libsignal_protocol::kem::KeyType::Kyber1024 {
                return Err(CouraError::InvalidKey);
            }
            let mut rng = rand09::rngs::OsRng.unwrap_err();
            let (ss, ct) = kpk.encapsulate(&mut rng).map_err(|_| CouraError::Internal("kem".into()))?;
            let ss = Zeroizing::new(ss.to_vec());
            let key = combine(&classic, &ss, &ct, kem_pk);
            let body = nip44::encrypt_with_nonce(plaintext, &key, &random_nonce())?;
            Ok(format!("{PREFIX}{}:{body}", B64URL.encode(&ct)))
        }
    }
}

// Opens either form; the hybrid one with this account's envelope key.
pub fn decrypt(content: &str, recipient_sk: &[u8; 32], sender_pk_hex: &str) -> CouraResult<Vec<u8>> {
    let sk = secp256k1::SecretKey::from_slice(recipient_sk)?;
    let pk = nip44::parse_xonly_pubkey(sender_pk_hex)?;
    let classic = nip44::conversation_key(&sk, &pk)?;
    match content.strip_prefix(PREFIX) {
        None => nip44::decrypt_payload(content, &classic),
        Some(rest) => {
            let (ct_b64, body) = rest.split_once(':').ok_or(CouraError::InvalidFormat)?;
            let ct = B64URL.decode(ct_b64.as_bytes())?;
            let kp = kem_keypair(recipient_sk);
            let boxed: Box<[u8]> = ct.clone().into();
            let ss = Zeroizing::new(kp.secret_key.decapsulate(&boxed).map_err(|_| CouraError::DecryptionFailed)?.to_vec());
            let key = combine(&classic, &ss, &ct, &kp.public_key.serialize());
            nip44::decrypt_payload(body, &key)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn keypair() -> ([u8; 32], String) {
        let secp = secp256k1::Secp256k1::new();
        let (sk, pk) = secp.generate_keypair(&mut rand::thread_rng());
        (sk.secret_bytes(), hex::encode(pk.x_only_public_key().0.serialize()))
    }

    #[test]
    fn hybrid_envelope_roundtrip_and_classic_still_reads() {
        let (eph, eph_pub) = keypair();
        let (rec, rec_pub) = keypair();
        let kem = kem_public(&rec);
        assert_eq!(kem, kem_public(&rec));
        let c = encrypt(b"seal", &eph, &rec_pub, Some(&kem)).unwrap();
        assert!(c.starts_with(PREFIX));
        assert_eq!(decrypt(&c, &rec, &eph_pub).unwrap(), b"seal");
        // Plain NIP-44 (no envelope key known) still opens.
        let p = encrypt(b"seal", &eph, &rec_pub, None).unwrap();
        assert!(!p.starts_with(PREFIX));
        assert_eq!(decrypt(&p, &rec, &eph_pub).unwrap(), b"seal");
        // Another recipient cannot open it; a swapped ciphertext breaks it.
        let (other, _) = keypair();
        assert!(decrypt(&c, &other, &eph_pub).is_err());
        let tampered = c.replacen("k1:", "k1:AA", 1);
        assert!(decrypt(&tampered, &rec, &eph_pub).is_err());
        // The classic key alone (what breaking secp256k1 would give) does not open the hybrid body.
        let sk = secp256k1::SecretKey::from_slice(&rec).unwrap();
        let classic = nip44::conversation_key(&sk, &nip44::parse_xonly_pubkey(&eph_pub).unwrap()).unwrap();
        let body = c.strip_prefix(PREFIX).unwrap().split_once(':').unwrap().1;
        assert!(nip44::decrypt_payload(body, &classic).is_err());
    }
}
