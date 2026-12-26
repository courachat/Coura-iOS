// Password-based symmetric encryption (.coura files, keyed messages). The key is derived from the
// password with Argon2id (64 MiB, 3 passes, 1 lane), fixed by the format: memory-hard, so GPUs lose
// their edge against a file that leaked. COURA had no users yet when it moved to Argon2id, so the
// earlier PBKDF2 formats (CPW1/CPW2) are not read at all.
//
// CPA1 (all in memory, keyed messages):
//   [magic 4: b"CPA1"] [salt 16] [nonce 12] [ciphertext+tag], ChaCha20-Poly1305.
// CPA2 (streaming, .coura files), header of 36 bytes written once at the start:
//   [magic 4: b"CPA2"] [salt 16] [FileHeader::to_bytes() 16]
// followed by the chunks sealed by files::FileEncryptor (same protection against
// reordering/truncation/injection as the CFV1 network format, see files/mod.rs). The derivation runs
// once per file, when the encryptor/decryptor is created, not per chunk.

use crate::error::{CouraError, CouraResult};
use crate::files::{FileDecryptor, FileEncryptor, FileHeader};
use chacha20poly1305::aead::{Aead, KeyInit};
use chacha20poly1305::{ChaCha20Poly1305, Key, Nonce};
use rand::RngCore;

const MAGIC_A: [u8; 4] = *b"CPA1";
// Argon2id: 64 MiB, 3 passes, 1 lane (above the OWASP minimum of 19 MiB / 2 passes). About 2 s on an
// old 32-bit phone, less on 64-bit ones, once per file, message or identity.
const ARGON_M_KIB: u32 = 64 * 1024;
const ARGON_T: u32 = 3;
const ARGON_P: u32 = 1;
const SALT_LEN: usize = 16;
const NONCE_LEN: usize = 12;
const HEADER_LEN: usize = 4 + SALT_LEN + NONCE_LEN; // 32

// Argon2id key (32 bytes) from a password and a salt.
pub(crate) fn argon2id_key(password: &str, salt: &[u8]) -> CouraResult<[u8; 32]> {
    use argon2::{Algorithm, Argon2, Params, Version};
    let params = Params::new(ARGON_M_KIB, ARGON_T, ARGON_P, Some(32))
        .map_err(|_| CouraError::Internal("argon2 params".into()))?;
    let mut key = [0u8; 32];
    Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
        .hash_password_into(password.as_bytes(), salt, &mut key)
        .map_err(|_| CouraError::Internal("argon2 failed".into()))?;
    Ok(key)
}

// Argon2id fingerprint of a short secret the user chose (the chat lock code), same parameters as
// the file keys. The salt (random, stored with the fingerprint) must be at least 8 bytes.
pub fn argon2id_hash(password: &str, salt: &[u8]) -> CouraResult<Vec<u8>> {
    if salt.len() < 8 {
        return Err(CouraError::InvalidFormat);
    }
    Ok(argon2id_key(password, salt)?.to_vec())
}

// Encrypts content with a key derived from the password (Argon2id, CPA1). Returns the
// self-contained blob (magic + salt + nonce + ciphertext).
pub fn password_encrypt(password: &str, plaintext: &[u8]) -> CouraResult<Vec<u8>> {
    let mut salt = [0u8; SALT_LEN];
    rand::thread_rng().fill_bytes(&mut salt);
    let mut nonce_bytes = [0u8; NONCE_LEN];
    rand::thread_rng().fill_bytes(&mut nonce_bytes);

    let key_bytes = argon2id_key(password, &salt)?;
    let cipher = ChaCha20Poly1305::new(Key::from_slice(&key_bytes));
    let nonce = Nonce::from_slice(&nonce_bytes);
    let ciphertext = cipher
        .encrypt(nonce, plaintext)
        .map_err(|_| CouraError::Internal("password_encrypt failed".into()))?;

    let mut out = Vec::with_capacity(HEADER_LEN + ciphertext.len());
    out.extend_from_slice(&MAGIC_A);
    out.extend_from_slice(&salt);
    out.extend_from_slice(&nonce_bytes);
    out.extend_from_slice(&ciphertext);
    Ok(out)
}

// Decrypts a blob produced by password_encrypt with the same password.
pub fn password_decrypt(password: &str, blob: &[u8]) -> CouraResult<Vec<u8>> {
    if blob.len() < HEADER_LEN {
        return Err(CouraError::InvalidFormat);
    }
    let salt = &blob[4..4 + SALT_LEN];
    let nonce_bytes = &blob[4 + SALT_LEN..HEADER_LEN];
    let ciphertext = &blob[HEADER_LEN..];

    if blob[0..4] != MAGIC_A {
        return Err(CouraError::InvalidFormat);
    }
    let key_bytes = argon2id_key(password, salt)?;
    let cipher = ChaCha20Poly1305::new(Key::from_slice(&key_bytes));
    let nonce = Nonce::from_slice(nonce_bytes);
    cipher
        .decrypt(nonce, ciphertext)
        .map_err(|_| CouraError::DecryptionFailed)
}

// CPA2: streaming password encryption/decryption
pub const CPA2_MAGIC: [u8; 4] = *b"CPA2";
pub const CPA2_SALT_LEN: usize = 16;
pub const CPA2_HEADER_LEN: usize = 4 + CPA2_SALT_LEN + crate::files::HEADER_LEN; // 36

pub struct PasswordFileEncryptor {
    inner: FileEncryptor,
}

impl PasswordFileEncryptor {
    // Creates an encryptor: derives a key from the password (random salt) and builds the underlying
    // FileEncryptor. Also returns the full CPA2 header (36 bytes) to write as is at the start of
    // the file; the caller never needs to know the salt or the derived key.
    pub fn new(password: &str, chunk_size: u32) -> CouraResult<(Self, Vec<u8>)> {
        let mut salt = [0u8; CPA2_SALT_LEN];
        rand::thread_rng().fill_bytes(&mut salt);
        let key = argon2id_key(password, &salt)?;
        let (inner, file_header) = FileEncryptor::new(key, chunk_size)?;

        let mut header = Vec::with_capacity(CPA2_HEADER_LEN);
        header.extend_from_slice(&CPA2_MAGIC);
        header.extend_from_slice(&salt);
        header.extend_from_slice(&file_header.to_bytes());
        Ok((Self { inner }, header))
    }

    pub fn seal_chunk(&mut self, plaintext: &[u8], is_last: bool) -> CouraResult<Vec<u8>> {
        self.inner.seal_chunk(plaintext, is_last)
    }

    pub fn is_finished(&self) -> bool {
        self.inner.is_finished()
    }
}

pub struct PasswordFileDecryptor {
    inner: FileDecryptor,
}

impl PasswordFileDecryptor {
    // Rebuilds a decryptor from the password and the CPA2 header read at the start of the file (36
    // bytes, see PasswordFileEncryptor::new). A wrong password does NOT make this call fail (the
    // derivation always succeeds): it produces a wrong key, and the failure only shows on the first open_chunk
    // (invalid Poly1305 tag), same as password_decrypt (CPA1).
    pub fn from_header(password: &str, header: &[u8]) -> CouraResult<Self> {
        if header.len() < CPA2_HEADER_LEN {
            return Err(CouraError::InvalidFormat);
        }
        let salt = &header[4..4 + CPA2_SALT_LEN];
        let file_header = FileHeader::from_bytes(&header[4 + CPA2_SALT_LEN..CPA2_HEADER_LEN])?;
        if header[0..4] != CPA2_MAGIC {
            return Err(CouraError::InvalidFormat);
        }
        let key = argon2id_key(password, salt)?;
        Ok(Self {
            inner: FileDecryptor::from_header(key, &file_header),
        })
    }

    pub fn open_chunk(&mut self, ciphertext_with_tag: &[u8], is_last: bool) -> CouraResult<Vec<u8>> {
        self.inner.open_chunk(ciphertext_with_tag, is_last)
    }

    pub fn is_finished(&self) -> bool {
        self.inner.is_finished()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn new_blobs_use_argon2id() {
        let blob = password_encrypt("hunter2", b"x").unwrap();
        assert_eq!(&blob[0..4], b"CPA1");
    }

    #[test]
    fn password_roundtrip() {
        let blob = password_encrypt("hunter2", b"secret content").unwrap();
        let out = password_decrypt("hunter2", &blob).unwrap();
        assert_eq!(out, b"secret content");
    }

    #[test]
    fn wrong_password_fails() {
        let blob = password_encrypt("hunter2", b"secret content").unwrap();
        assert!(password_decrypt("wrong", &blob).is_err());
    }

    #[test]
    fn tampered_blob_fails() {
        let mut blob = password_encrypt("hunter2", b"secret content").unwrap();
        let last = blob.len() - 1;
        blob[last] ^= 0x01;
        assert!(password_decrypt("hunter2", &blob).is_err());
    }

    // CPA2 (streaming)

    #[test]
    fn cpa2_roundtrip_single_chunk() {
        let (mut enc, header) = PasswordFileEncryptor::new("hunter2", 65536).unwrap();
        let sealed = enc.seal_chunk(b"secret content", true).unwrap();
        assert!(enc.is_finished());

        let mut dec = PasswordFileDecryptor::from_header("hunter2", &header).unwrap();
        let recovered = dec.open_chunk(&sealed, true).unwrap();
        assert_eq!(recovered, b"secret content");
        assert!(dec.is_finished());
    }

    #[test]
    fn cpa2_roundtrip_multi_chunks() {
        let chunk_size = 65536u32;
        let (mut enc, header) = PasswordFileEncryptor::new("hunter2", chunk_size).unwrap();
        let chunks_plain = vec![
            vec![0xAAu8; chunk_size as usize],
            vec![0xBBu8; chunk_size as usize],
            vec![0xCCu8; 30_000],
        ];
        let mut sealed = Vec::new();
        for (i, p) in chunks_plain.iter().enumerate() {
            sealed.push(enc.seal_chunk(p, i == chunks_plain.len() - 1).unwrap());
        }

        let mut dec = PasswordFileDecryptor::from_header("hunter2", &header).unwrap();
        for (i, s) in sealed.iter().enumerate() {
            let is_last = i == sealed.len() - 1;
            assert_eq!(dec.open_chunk(s, is_last).unwrap(), chunks_plain[i]);
        }
        assert!(dec.is_finished());
    }

    // Simulated ~6.4 MB file (100 chunks): the costly Argon2id derivation must run only once, not per
    // chunk, and the content must never go through as a single block.
    #[test]
    fn cpa2_roundtrip_large_file_streaming() {
        let chunk_size = 65536u32;
        let (mut enc, header) = PasswordFileEncryptor::new("hunter2", chunk_size).unwrap();
        let mut dec = PasswordFileDecryptor::from_header("hunter2", &header).unwrap();
        let total_chunks = 100;
        for i in 0..total_chunks {
            let is_last = i == total_chunks - 1;
            let plaintext: Vec<u8> = (0..chunk_size)
                .map(|j| ((i as u32).wrapping_add(j) & 0xFF) as u8)
                .collect();
            let sealed = enc.seal_chunk(&plaintext, is_last).unwrap();
            let recovered = dec.open_chunk(&sealed, is_last).unwrap();
            assert_eq!(recovered, plaintext);
        }
        assert!(dec.is_finished());
    }

    #[test]
    fn cpa2_wrong_password_fails_at_open_chunk() {
        let (mut enc, header) = PasswordFileEncryptor::new("hunter2", 65536).unwrap();
        let sealed = enc.seal_chunk(b"secret content", true).unwrap();

        // from_header always succeeds (the derivation cannot know whether the password is right); the
        // failure comes when decrypting the chunk.
        let mut dec = PasswordFileDecryptor::from_header("wrong", &header).unwrap();
        assert!(dec.open_chunk(&sealed, true).is_err());
    }

    #[test]
    fn cpa2_tampered_chunk_fails() {
        let (mut enc, header) = PasswordFileEncryptor::new("hunter2", 65536).unwrap();
        let mut sealed = enc.seal_chunk(b"secret content", true).unwrap();
        sealed[0] ^= 0x01;

        let mut dec = PasswordFileDecryptor::from_header("hunter2", &header).unwrap();
        assert!(dec.open_chunk(&sealed, true).is_err());
    }

    #[test]
    fn cpa2_header_rejects_wrong_magic() {
        let (_enc, mut header) = PasswordFileEncryptor::new("hunter2", 65536).unwrap();
        header[0..4].copy_from_slice(b"XXXX");
        assert!(PasswordFileDecryptor::from_header("hunter2", &header).is_err());
    }

    #[test]
    fn cpa2_header_rejects_short_bytes() {
        assert!(PasswordFileDecryptor::from_header("hunter2", &[0u8; 8]).is_err());
    }

    // Two files encrypted with the same password (where the derivation would give the same key if the
    // salt were fixed) must still produce different ciphertexts: random salt per file.
    #[test]
    fn cpa2_same_password_different_files_produce_different_headers_and_ciphertexts() {
        let (mut e1, h1) = PasswordFileEncryptor::new("hunter2", 65536).unwrap();
        let (mut e2, h2) = PasswordFileEncryptor::new("hunter2", 65536).unwrap();
        assert_ne!(h1, h2);
        let s1 = e1.seal_chunk(b"identical content", true).unwrap();
        let s2 = e2.seal_chunk(b"identical content", true).unwrap();
        assert_ne!(s1, s2);
    }

    // CPA1 (all in memory) and CPA2 (streaming) must stay clearly distinguishable by their
    // magic, never mistaken for each other.
    #[test]
    fn blob_and_stream_headers_are_distinguishable() {
        let blob = password_encrypt("hunter2", b"x").unwrap();
        let (_enc, stream_header) = PasswordFileEncryptor::new("hunter2", 65536).unwrap();
        assert_eq!(&blob[0..4], b"CPA1");
        assert_eq!(&stream_header[0..4], b"CPA2");
        assert_ne!(&blob[0..4], &stream_header[0..4]);
    }

}
