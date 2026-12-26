// Streaming file encryption: the file is processed chunk by chunk, never loaded whole in memory.
//
// Format v1
//
// Header (16 fixed bytes):
//   [magic 4: b"CFV1"] [nonce_prefix 8: random] [chunk_size 4 BE]
//
// Chunks (sequence, while is_last=false):
//   [ciphertext...] [Poly1305 tag 16]
//
// Each chunk is encrypted independently with ChaCha20-Poly1305:
//   - key (32 bytes)   : the same key for the whole file (generated separately)
//   - nonce (12 bytes) : nonce_prefix (8) || chunk_index_u32_be (4)
//   - AAD (9 bytes)    : chunk_index_u32_be || is_last_u8 || chunk_size_u32_be
//
// Security properties
//
// No reordering: the AAD includes chunk_index. An attacker swapping two chunks changes their
// indices → the tag no longer verifies.
//
// No truncation: the last chunk has is_last=true in its AAD. An attacker cutting before the actual
// last chunk cannot forge a chunk that verifies with is_last=true (it would need the key).
//
// No injection after the end: the decoder switches to the `finished` state after seeing
// is_last=true and refuses any following chunk. Data appended after the legitimate end is rejected.
//
// No nonce collision: nonce = prefix(8 random) || chunk_index. Two chunks of the same file have
// different indices → distinct nonces. Two different files have different prefixes (with
// probability ~1 - 2^-64), and different keys anyway.
//
// What this module does NOT do
//
//   - Disk I/O: the core does not read/write files. The app calls `seal_chunk` in 64 KB pieces and
//     writes each result to disk or to the HTTP body.
//   - Encrypting the file key: the 32-byte key must be sent encrypted separately (e.g. with NIP-44
//     to the recipient). This module only encrypts the content.
//   - Metadata (name, MIME type): handled by the app, outside this stream. The header only holds
//     what decoding strictly needs.

// Submodules
//   blossom    : Nostr authorization (BUD-11) for talking to a Blossom blob hosting server.
//   url_safety : SSRF validation of Blossom URLs + private IP check.
pub mod blossom;
pub mod url_safety;
pub use blossom::{
    blob_hash_hex, build_authorization_header_value, decode_authorization_header_value,
    AuthorizationParams, BlobHasher, BlossomAction, AUTHORIZATION_KIND,
};
pub use url_safety::{
    check_blossom_url_safe, is_ip_allowed_for_public_use, SafeBlossomUrl, UrlSafetyError,
};

use crate::error::{CouraError, CouraResult};
use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{ChaCha20Poly1305, Key, Nonce};
use rand::RngCore;
use zeroize::Zeroize;

// Format constants
pub const MAGIC: [u8; 4] = *b"CFV1";
pub const HEADER_LEN: usize = 16;
pub const TAG_LEN: usize = 16; // Poly1305
pub const KEY_LEN: usize = 32;
pub const NONCE_PREFIX_LEN: usize = 8;

// Default chunk size: 64 KB. Trade-off:
//   - Too small → relative tag overhead (16/64K = 0.024%, acceptable; 16/1K = 1.6%, costly)
//   - Too large → memory per chunk (the app needs a buffer of that size)
// 64 KB is the usual sweet spot for streaming.
pub const DEFAULT_CHUNK_SIZE: u32 = 65_536;

// Validation bounds, to reject absurd values.
pub const MIN_CHUNK_SIZE: u32 = 1024; // 1 KB
pub const MAX_CHUNK_SIZE: u32 = 4 * 1024 * 1024; // 4 MB

// Encrypted file header
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FileHeader {
    pub nonce_prefix: [u8; NONCE_PREFIX_LEN],
    pub chunk_size: u32,
}

impl FileHeader {
    // Serializes the header into exactly 16 bytes, ready to write at the start of the encrypted
    // file. Big-endian for cross-platform interop.
    pub fn to_bytes(&self) -> [u8; HEADER_LEN] {
        let mut out = [0u8; HEADER_LEN];
        out[0..4].copy_from_slice(&MAGIC);
        out[4..12].copy_from_slice(&self.nonce_prefix);
        out[12..16].copy_from_slice(&self.chunk_size.to_be_bytes());
        out
    }

    pub fn from_bytes(bytes: &[u8]) -> CouraResult<Self> {
        if bytes.len() < HEADER_LEN {
            return Err(CouraError::InvalidFormat);
        }
        if &bytes[0..4] != MAGIC {
            // Not a COURA file (or corrupted magic / a future version not known yet).
            return Err(CouraError::InvalidFormat);
        }
        let mut nonce_prefix = [0u8; NONCE_PREFIX_LEN];
        nonce_prefix.copy_from_slice(&bytes[4..12]);
        let chunk_size = u32::from_be_bytes([
            bytes[12], bytes[13], bytes[14], bytes[15],
        ]);
        if !(MIN_CHUNK_SIZE..=MAX_CHUNK_SIZE).contains(&chunk_size) {
            // A malformed (possibly tampered) header asking for huge or tiny chunks: refuse rather
            // than allocate 4 GB for decoding.
            return Err(CouraError::InvalidFormat);
        }
        Ok(Self {
            nonce_prefix,
            chunk_size,
        })
    }
}

// FileEncryptor: encrypts chunk by chunk
pub struct FileEncryptor {
    key: [u8; KEY_LEN],
    nonce_prefix: [u8; NONCE_PREFIX_LEN],
    next_chunk_index: u32,
    chunk_size: u32,
    finished: bool, // true after sealing a chunk with is_last=true
}

impl Zeroize for FileEncryptor {
    fn zeroize(&mut self) {
        self.key.zeroize();
    }
}

impl Drop for FileEncryptor {
    fn drop(&mut self) {
        self.zeroize();
    }
}

impl FileEncryptor {
    // Creates an encryptor with a given key. The app is responsible for the key (randomly
    // generated, encrypted for the recipient with NIP-44). Also returns the header to write at the
    // start of the encrypted file.
    pub fn new(key: [u8; KEY_LEN], chunk_size: u32) -> CouraResult<(Self, FileHeader)> {
        if !(MIN_CHUNK_SIZE..=MAX_CHUNK_SIZE).contains(&chunk_size) {
            return Err(CouraError::InvalidFormat);
        }
        let mut nonce_prefix = [0u8; NONCE_PREFIX_LEN];
        rand::thread_rng().fill_bytes(&mut nonce_prefix);
        let header = FileHeader {
            nonce_prefix,
            chunk_size,
        };
        Ok((
            Self {
                key,
                nonce_prefix,
                next_chunk_index: 0,
                chunk_size,
                finished: false,
            },
            header,
        ))
    }

    // Variant that generates a random key, and also returns it so the app can encrypt it for the
    // recipient with NIP-44.
    pub fn new_with_random_key(
        chunk_size: u32,
    ) -> CouraResult<(Self, [u8; KEY_LEN], FileHeader)> {
        let mut key = [0u8; KEY_LEN];
        rand::thread_rng().fill_bytes(&mut key);
        let (enc, header) = Self::new(key, chunk_size)?;
        Ok((enc, key, header))
    }

    // Encrypts a plaintext chunk. Returns ciphertext + tag concatenated (16-byte tag at the end).
    // The app writes this blob straight into the stream (file / HTTP body).
    //
    // `is_last=true` MUST be passed for the last chunk (authenticated end-of-stream marker). After
    // that, no more `seal_chunk` calls are allowed.
    //
    // The plaintext may be shorter than chunk_size (typically the last chunk) but never longer:
    // that would be an app bug.
    pub fn seal_chunk(
        &mut self,
        plaintext: &[u8],
        is_last: bool,
    ) -> CouraResult<Vec<u8>> {
        if self.finished {
            return Err(CouraError::Internal(
                "seal_chunk after is_last=true".into(),
            ));
        }
        if plaintext.len() > self.chunk_size as usize {
            return Err(CouraError::InvalidFormat);
        }

        let nonce = build_nonce(&self.nonce_prefix, self.next_chunk_index);
        let aad = build_aad(self.next_chunk_index, is_last, self.chunk_size);

        let cipher = ChaCha20Poly1305::new(Key::from_slice(&self.key));
        let ciphertext = cipher
            .encrypt(
                Nonce::from_slice(&nonce),
                Payload {
                    msg: plaintext,
                    aad: &aad,
                },
            )
            .map_err(|_| CouraError::Internal("chacha20poly1305 encrypt failed".into()))?;

        self.next_chunk_index = self.next_chunk_index.wrapping_add(1);
        if is_last {
            self.finished = true;
        }
        Ok(ciphertext)
    }

    pub fn is_finished(&self) -> bool {
        self.finished
    }
}

// FileDecryptor: decrypts chunk by chunk
pub struct FileDecryptor {
    key: [u8; KEY_LEN],
    nonce_prefix: [u8; NONCE_PREFIX_LEN],
    next_chunk_index: u32,
    #[allow(dead_code)] // kept for introspection, not read here
    chunk_size: u32,
    finished: bool,
}

impl Zeroize for FileDecryptor {
    fn zeroize(&mut self) {
        self.key.zeroize();
    }
}

impl Drop for FileDecryptor {
    fn drop(&mut self) {
        self.zeroize();
    }
}

impl FileDecryptor {
    // Builds a decoder from the key (received encrypted, e.g. with NIP-44, then decrypted by the
    // app) and the header read at the start of the stream.
    pub fn from_header(key: [u8; KEY_LEN], header: &FileHeader) -> Self {
        Self {
            key,
            nonce_prefix: header.nonce_prefix,
            next_chunk_index: 0,
            chunk_size: header.chunk_size,
            finished: false,
        }
    }

    // Decrypts a ciphertext chunk (which must include the 16-byte tag at the end). Returns the
    // plaintext. Fails if:
    //   - the key is wrong
    //   - the ciphertext or tag were modified
    //   - the chunks are out of order (the chunk_index AAD does not match)
    //   - a chunk comes after a chunk marked is_last=true (anti-injection)
    //   - the is_last argument does not match what was authenticated
    pub fn open_chunk(
        &mut self,
        ciphertext_with_tag: &[u8],
        is_last: bool,
    ) -> CouraResult<Vec<u8>> {
        if self.finished {
            // The stream is already finished from an authenticated point of view. Any extra chunk
            // is data injected by an attacker after the actual last chunk.
            return Err(CouraError::DecryptionFailed);
        }
        if ciphertext_with_tag.len() < TAG_LEN {
            return Err(CouraError::InvalidFormat);
        }
        let nonce = build_nonce(&self.nonce_prefix, self.next_chunk_index);
        let aad = build_aad(self.next_chunk_index, is_last, self.chunk_size);

        let cipher = ChaCha20Poly1305::new(Key::from_slice(&self.key));
        let plaintext = cipher
            .decrypt(
                Nonce::from_slice(&nonce),
                Payload {
                    msg: ciphertext_with_tag,
                    aad: &aad,
                },
            )
            .map_err(|_| CouraError::DecryptionFailed)?;

        self.next_chunk_index = self.next_chunk_index.wrapping_add(1);
        if is_last {
            self.finished = true;
        }
        Ok(plaintext)
    }

    pub fn is_finished(&self) -> bool {
        self.finished
    }
}

// Internal helpers

// Builds a 12-byte ChaCha20-Poly1305 nonce: 8 random bytes from the file + 4 bytes of big-endian
// index. Two chunks of the same file can NEVER have the same nonce (indices are unique).
fn build_nonce(prefix: &[u8; NONCE_PREFIX_LEN], chunk_index: u32) -> [u8; 12] {
    let mut nonce = [0u8; 12];
    nonce[0..8].copy_from_slice(prefix);
    nonce[8..12].copy_from_slice(&chunk_index.to_be_bytes());
    nonce
}

// AAD attached to each chunk: chunk_index || is_last_flag || chunk_size.
//   - chunk_index (u32 BE) : swapping two chunks → broken tags
//   - is_last (u8)         : an attacker cannot forge a fake "last chunk"
//   - chunk_size (u32 BE)  : chunk_size is a header parameter; including it in every AAD
//     authenticates the header transitively (defense in depth). An attacker changing the header
//     chunk_size to disturb the split would see EVERY tag fail.
fn build_aad(chunk_index: u32, is_last: bool, chunk_size: u32) -> [u8; 9] {
    let mut aad = [0u8; 9];
    aad[0..4].copy_from_slice(&chunk_index.to_be_bytes());
    aad[4] = if is_last { 1 } else { 0 };
    aad[5..9].copy_from_slice(&chunk_size.to_be_bytes());
    aad
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixed_key() -> [u8; KEY_LEN] {
        // Fixed key for deterministic tests (never used in production).
        let mut k = [0u8; KEY_LEN];
        for (i, b) in k.iter_mut().enumerate() {
            *b = (i as u8).wrapping_add(1);
        }
        k
    }

    // Header
    #[test]
    fn header_roundtrip() {
        let h = FileHeader {
            nonce_prefix: [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x00, 0x11],
            chunk_size: DEFAULT_CHUNK_SIZE,
        };
        let bytes = h.to_bytes();
        assert_eq!(bytes.len(), HEADER_LEN);
        let parsed = FileHeader::from_bytes(&bytes).unwrap();
        assert_eq!(parsed, h);
    }

    #[test]
    fn header_rejects_wrong_magic() {
        let mut bytes = [0u8; HEADER_LEN];
        bytes[0..4].copy_from_slice(b"XXXX");
        assert!(matches!(
            FileHeader::from_bytes(&bytes),
            Err(CouraError::InvalidFormat)
        ));
    }

    #[test]
    fn header_rejects_bogus_chunk_size() {
        let h = FileHeader {
            nonce_prefix: [0u8; 8],
            chunk_size: 0, // too small
        };
        let bytes = h.to_bytes();
        assert!(FileHeader::from_bytes(&bytes).is_err());

        let h = FileHeader {
            nonce_prefix: [0u8; 8],
            chunk_size: 100_000_000, // 100 MB, beyond MAX
        };
        let bytes = h.to_bytes();
        assert!(FileHeader::from_bytes(&bytes).is_err());
    }

    #[test]
    fn header_rejects_short_bytes() {
        assert!(FileHeader::from_bytes(&[0u8; 8]).is_err());
    }

    // Small file round trip (1 chunk)
    #[test]
    fn roundtrip_single_chunk() {
        let key = fixed_key();
        let (mut enc, header) = FileEncryptor::new(key, DEFAULT_CHUNK_SIZE).unwrap();
        let plaintext = b"Content of a small file";
        let sealed = enc.seal_chunk(plaintext, true).unwrap();
        assert!(enc.is_finished());

        let mut dec = FileDecryptor::from_header(key, &header);
        let recovered = dec.open_chunk(&sealed, true).unwrap();
        assert_eq!(recovered, plaintext);
        assert!(dec.is_finished());
    }

    // Multi-chunk round trip
    #[test]
    fn roundtrip_multi_chunks() {
        let key = fixed_key();
        // Simulates a 3-chunk file: 64 KB + 64 KB + 30 KB.
        let chunk_size = DEFAULT_CHUNK_SIZE;
        let (mut enc, header) = FileEncryptor::new(key, chunk_size).unwrap();

        let chunks_plain = vec![
            vec![0xAAu8; chunk_size as usize],
            vec![0xBBu8; chunk_size as usize],
            vec![0xCCu8; 30_000], // shorter last chunk
        ];

        let mut sealed = Vec::new();
        for (i, p) in chunks_plain.iter().enumerate() {
            let is_last = i == chunks_plain.len() - 1;
            sealed.push(enc.seal_chunk(p, is_last).unwrap());
        }

        let mut dec = FileDecryptor::from_header(key, &header);
        for (i, s) in sealed.iter().enumerate() {
            let is_last = i == sealed.len() - 1;
            let p = dec.open_chunk(s, is_last).unwrap();
            assert_eq!(p, chunks_plain[i]);
        }
        assert!(dec.is_finished());
    }

    // Large simulated file (100 chunks = ~6.4 MB)
    // The core must never hold the whole content in memory.
    #[test]
    fn roundtrip_large_file_streaming() {
        let key = fixed_key();
        let chunk_size = DEFAULT_CHUNK_SIZE;
        let (mut enc, header) = FileEncryptor::new(key, chunk_size).unwrap();
        let mut dec = FileDecryptor::from_header(key, &header);
        let total_chunks = 100;

        let mut total_bytes = 0usize;
        for i in 0..total_chunks {
            let is_last = i == total_chunks - 1;
            // Predictable payload, to check what comes back.
            let plaintext: Vec<u8> = (0..chunk_size)
                .map(|j| ((i as u32).wrapping_add(j) & 0xFF) as u8)
                .collect();

            let sealed = enc.seal_chunk(&plaintext, is_last).unwrap();
            // Streaming: each encrypted chunk is decrypted and checked right away; chunks are never
            // all held in memory.
            let recovered = dec.open_chunk(&sealed, is_last).unwrap();
            assert_eq!(recovered, plaintext);
            total_bytes += recovered.len();
        }
        assert_eq!(total_bytes, total_chunks * chunk_size as usize);
        assert!(dec.is_finished());
    }

    // Security: tampered chunk
    #[test]
    fn tampered_chunk_fails_decryption() {
        let key = fixed_key();
        let (mut enc, header) = FileEncryptor::new(key, DEFAULT_CHUNK_SIZE).unwrap();
        let mut sealed = enc.seal_chunk(b"payload", true).unwrap();
        sealed[0] ^= 0x01; // flip a bit

        let mut dec = FileDecryptor::from_header(key, &header);
        assert!(matches!(
            dec.open_chunk(&sealed, true),
            Err(CouraError::DecryptionFailed)
        ));
    }

    // Security: wrong key
    #[test]
    fn wrong_key_fails() {
        let key1 = fixed_key();
        let mut key2 = fixed_key();
        key2[0] ^= 0x01;

        let (mut enc, header) = FileEncryptor::new(key1, DEFAULT_CHUNK_SIZE).unwrap();
        let sealed = enc.seal_chunk(b"secret", true).unwrap();

        let mut dec = FileDecryptor::from_header(key2, &header);
        assert!(dec.open_chunk(&sealed, true).is_err());
    }

    // Security: chunk reordering detected
    // The AAD contains chunk_index. If an attacker swaps chunk 0 and chunk 1, the decoder checks
    // the tag of the presented "chunk 0" (actually the signed chunk 1) with chunk_index=0 in the
    // AAD: mismatch → rejected.
    #[test]
    fn reordering_chunks_fails() {
        let key = fixed_key();
        let (mut enc, header) = FileEncryptor::new(key, DEFAULT_CHUNK_SIZE).unwrap();
        let _s0 = enc.seal_chunk(b"chunk zero", false).unwrap();
        let s1 = enc.seal_chunk(b"chunk one", true).unwrap();

        let mut dec = FileDecryptor::from_header(key, &header);
        // Present s1 first: the AAD says chunk_index=0, but s1 was encrypted with AAD
        // chunk_index=1.
        assert!(matches!(
            dec.open_chunk(&s1, false),
            Err(CouraError::DecryptionFailed)
        ));
    }

    // Security: truncation detected
    // An attacker presents chunk 0 as is_last=true when a chunk 1 should follow. The is_last AAD
    // differs → rejected.
    #[test]
    fn truncation_attack_fails() {
        let key = fixed_key();
        let (mut enc, header) = FileEncryptor::new(key, DEFAULT_CHUNK_SIZE).unwrap();
        // Alice did send 2 chunks
        let s0 = enc.seal_chunk(b"first", false).unwrap();
        let _s1 = enc.seal_chunk(b"second (final)", true).unwrap();

        // The attacker cuts and presents s0 alone as is_last=true
        let mut dec = FileDecryptor::from_header(key, &header);
        assert!(matches!(
            dec.open_chunk(&s0, true),
            Err(CouraError::DecryptionFailed)
        ));
    }

    // Security: injection after the end detected
    // The attacker appends a chunk after the actual last one. The decoder is in the `finished`
    // state and refuses any extra chunk.
    #[test]
    fn injection_after_last_fails() {
        let key = fixed_key();
        let (mut enc, header) = FileEncryptor::new(key, DEFAULT_CHUNK_SIZE).unwrap();
        let s0 = enc.seal_chunk(b"data", true).unwrap();

        // An attacker encrypts their own chunk with their own key: they lack the right one, but it
        // does not matter, the decoder is finished.
        let fake_key = [0xFFu8; KEY_LEN];
        let (mut fake_enc, _) = FileEncryptor::new(fake_key, DEFAULT_CHUNK_SIZE).unwrap();
        let injected = fake_enc.seal_chunk(b"injected", false).unwrap();

        let mut dec = FileDecryptor::from_header(key, &header);
        assert!(dec.open_chunk(&s0, true).is_ok());
        assert!(dec.is_finished());
        // The injected chunk is refused: even if an attacker with the key had encrypted it
        // properly, the decoder refuses based on its state.
        assert!(matches!(
            dec.open_chunk(&injected, true),
            Err(CouraError::DecryptionFailed)
        ));
    }

    // Security: seal_chunk after is_last=true refused
    #[test]
    fn seal_after_last_fails() {
        let key = fixed_key();
        let (mut enc, _header) = FileEncryptor::new(key, DEFAULT_CHUNK_SIZE).unwrap();
        enc.seal_chunk(b"final", true).unwrap();
        assert!(enc.seal_chunk(b"extra", false).is_err());
    }

    // Two files with the same key have different ciphertexts
    // The nonce_prefix is random → same content, same key, two distinct ciphertexts. Prevents
    // correlating identical files sent to several recipients.
    #[test]
    fn same_content_different_files_produce_different_ciphertexts() {
        let key = fixed_key();
        let plaintext = b"identical content";
        let (mut e1, _h1) = FileEncryptor::new(key, DEFAULT_CHUNK_SIZE).unwrap();
        let (mut e2, _h2) = FileEncryptor::new(key, DEFAULT_CHUNK_SIZE).unwrap();
        let s1 = e1.seal_chunk(plaintext, true).unwrap();
        let s2 = e2.seal_chunk(plaintext, true).unwrap();
        assert_ne!(s1, s2);
    }

    // A chunk longer than chunk_size is refused
    #[test]
    fn oversized_plaintext_refused() {
        let key = fixed_key();
        let (mut enc, _) = FileEncryptor::new(key, MIN_CHUNK_SIZE).unwrap();
        let too_big = vec![0u8; (MIN_CHUNK_SIZE + 1) as usize];
        assert!(matches!(
            enc.seal_chunk(&too_big, true),
            Err(CouraError::InvalidFormat)
        ));
    }

    // Nonce built correctly
    #[test]
    fn nonce_layout_is_prefix_then_index() {
        let prefix = [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x00, 0x11];
        let nonce = build_nonce(&prefix, 0x12345678);
        assert_eq!(&nonce[0..8], &prefix);
        assert_eq!(&nonce[8..12], &[0x12, 0x34, 0x56, 0x78]);
    }

    #[test]
    fn aad_layout_is_index_then_is_last_then_chunk_size() {
        let aad = build_aad(0x11223344, true, 65536);
        // index (4) || is_last (1) || chunk_size (4) = 9 bytes
        assert_eq!(
            aad,
            [0x11, 0x22, 0x33, 0x44, 0x01, 0x00, 0x01, 0x00, 0x00]
        );
        let aad = build_aad(0x11223344, false, 1024);
        assert_eq!(
            aad,
            [0x11, 0x22, 0x33, 0x44, 0x00, 0x00, 0x00, 0x04, 0x00]
        );
    }

    // A tampered chunk_size in the header breaks decryption: each chunk's AAD carries the
    // chunk_size, so an attacker changing the header to disturb the split sees the tags fail.
    #[test]
    fn tampered_chunk_size_in_header_breaks_decryption() {
        let key = fixed_key();
        let chunk_size = 4096u32;
        let (mut enc, header) = FileEncryptor::new(key, chunk_size).unwrap();
        let sealed = enc.seal_chunk(b"payload in one chunk", true).unwrap();

        // Serialized header, with the chunk_size tampered (bytes 12..16).
        let mut header_bytes = header.to_bytes();
        header_bytes[12..16].copy_from_slice(&8192u32.to_be_bytes());
        let tampered = FileHeader::from_bytes(&header_bytes).unwrap();
        assert_eq!(tampered.chunk_size, 8192); // actually modified

        // Decryptor built from the tampered header → the AAD no longer matches → invalid Poly1305
        // tag → failure.
        let mut dec = FileDecryptor::from_header(key, &tampered);
        assert!(dec.open_chunk(&sealed, true).is_err());
    }

    // A non-standard chunk size works
    #[test]
    fn arbitrary_valid_chunk_size_works() {
        let key = fixed_key();
        // 1500 = MTU-like size, valid between MIN and MAX
        let (mut enc, header) = FileEncryptor::new(key, 1500).unwrap();
        let payload = vec![0x55u8; 1500];
        let sealed = enc.seal_chunk(&payload, true).unwrap();
        let mut dec = FileDecryptor::from_header(key, &header);
        assert_eq!(dec.open_chunk(&sealed, true).unwrap(), payload);
    }

    // new_with_random_key exposes the key
    #[test]
    fn random_key_is_returned_for_transmission() {
        let (mut enc, key, header) =
            FileEncryptor::new_with_random_key(DEFAULT_CHUNK_SIZE).unwrap();
        // The returned key must allow decryption.
        let sealed = enc.seal_chunk(b"test", true).unwrap();
        let mut dec = FileDecryptor::from_header(key, &header);
        assert_eq!(dec.open_chunk(&sealed, true).unwrap(), b"test");
    }
}
