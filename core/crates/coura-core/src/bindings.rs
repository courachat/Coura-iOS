// UniFFI bindings: the surface exposed to Kotlin (Android) and Swift (iOS).
//
// This module BRIDGES the idiomatic Rust API (&[u8] references, fixed-size [u8;32] arrays,
// generics) and what UniFFI can marshal across the FFI boundary (owned Vec<u8>, owned String,
// simple structs, flat enums).
//
// Translation rules applied here:
//   - `&[u8]` / `&[u8; N]`    → `Vec<u8>` (owned in Rust, `ByteArray` in Kotlin, `Data` in Swift)
//   - `&str`                  → `String` (owned in Rust)
//   - `Result<T, CouraError>` → same Result; UniFFI turns it into a Kotlin exception
//     (CouraException.InvalidKey…) / a Swift throw with the same variant name
//
// The logic stays in the internal modules (crypto::, nostr::): this file ONLY adapts types and
// calls them. No cryptographic or protocol decision is made here.

use crate::crypto::nip44 as nip44_mod;
use crate::crypto::nip59 as nip59_mod;
use crate::error::{CouraError, CouraResult};
use crate::nostr::{event as event_mod, keys as keys_mod, message as message_mod};

// Direct re-exports (types used as is by UniFFI)
// These types are already simple (no references, no generics) and implement Serialize/Deserialize,
// so UniFFI marshals them without a wrapper. Re-exported at the crate root so the UDL scaffolding
// finds them.
pub use crate::nostr::event::{Event, UnsignedEvent};
pub use crate::nostr::keys::DerivedIdentity;
pub use crate::nostr::message::{DecryptedMessage, SendOptions, WrappedForRecipient};

// Identity / keys

pub fn coura_generate_random_identity() -> CouraResult<DerivedIdentity> {
    keys_mod::generate_random_identity()
}

pub fn coura_derive_identity_from_recovery_code(code: String) -> CouraResult<DerivedIdentity> {
    keys_mod::derive_identity_from_recovery_code(&code)
}

pub fn coura_generate_recovery_code() -> String {
    keys_mod::generate_recovery_code()
}

// Takes the pubkey as `Vec<u8>` rather than `[u8; 32]` (UniFFI does not marshal fixed-size arrays).
// The length is checked here and a typed error is returned for a wrong format, more useful to the
// caller than a silent panic.
pub fn coura_generate_coura_id(pubkey_x_only: Vec<u8>) -> CouraResult<String> {
    if pubkey_x_only.len() != 32 {
        return Err(CouraError::InvalidKey);
    }
    let mut arr = [0u8; 32];
    arr.copy_from_slice(&pubkey_x_only);
    Ok(keys_mod::generate_coura_id(&arr))
}

// NIP-01 Schnorr signatures
// event_hash = 32 bytes (Nostr event id, already a SHA-256). Returns 64 bytes (BIP-340 Schnorr
// signature).
pub fn coura_sign_schnorr(event_hash: Vec<u8>, privkey: Vec<u8>) -> CouraResult<Vec<u8>> {
    if event_hash.len() != 32 {
        return Err(CouraError::InvalidFormat);
    }
    let mut hash_arr = [0u8; 32];
    hash_arr.copy_from_slice(&event_hash);
    let sig = keys_mod::sign_schnorr(&hash_arr, &privkey)?;
    Ok(sig.to_vec())
}

pub fn coura_verify_schnorr(event_hash: Vec<u8>, signature: Vec<u8>, pubkey: Vec<u8>) -> bool {
    if event_hash.len() != 32 || signature.len() != 64 || pubkey.len() != 32 {
        return false;
    }
    let mut hash_arr = [0u8; 32];
    let mut sig_arr = [0u8; 64];
    let mut pk_arr = [0u8; 32];
    hash_arr.copy_from_slice(&event_hash);
    sig_arr.copy_from_slice(&signature);
    pk_arr.copy_from_slice(&pubkey);
    keys_mod::verify_schnorr(&hash_arr, &sig_arr, &pk_arr)
}

// NIP-01 events
// UnsignedEvent → Event (signs and returns the full event).
// Event → verify (recomputes the id + checks the sig).
// Event → JSON for sending to relays.

// Signs an event from its individual fields. Handier for Kotlin than building an UnsignedEvent
// first: one FFI call instead of two.
pub fn coura_sign_event(
    pubkey_hex: String,
    created_at: u64,
    kind: u32,
    tags: Vec<Vec<String>>,
    content: String,
    privkey: Vec<u8>,
) -> CouraResult<Event> {
    let unsigned = event_mod::UnsignedEvent::new(pubkey_hex, created_at, kind, tags, content);
    unsigned.sign(&privkey)
}

// Checks the signature + id consistency. Returns:
//   Ok(true)  : valid event
//   Ok(false) : invalid sig or mismatching id
//   Err       : malformed fields (bad hex, lengths)
pub fn coura_verify_event(event: Event) -> CouraResult<bool> {
    event.verify()
}

// Serializes an event for sending to a Nostr relay, in the compact canonical format (strict NIP-01
// escaping).
pub fn coura_event_to_json(event: Event) -> String {
    event.to_json()
}

// Parses the JSON of an event received from a relay. Returns InvalidFormat if the JSON is malformed
// or a mandatory field is missing.
pub fn coura_event_from_json(json: String) -> CouraResult<Event> {
    serde_json::from_str(&json).map_err(|_| CouraError::InvalidFormat)
}

// Computes the canonical NIP-01 id (SHA-256 of the strict serialization). Lets the app check an
// event BEFORE passing it to verify (benchmarks, tests).
pub fn coura_compute_event_id(
    pubkey_hex: String,
    created_at: u64,
    kind: u32,
    tags: Vec<Vec<String>>,
    content: String,
) -> Vec<u8> {
    let ue = event_mod::UnsignedEvent::new(pubkey_hex, created_at, kind, tags, content);
    ue.compute_id().to_vec()
}

// NIP-17 private DMs
// Main entry point for sending: produces the gift wraps ready to publish on the recipient's relays.
pub fn coura_send_direct_message(
    content: String,
    author_privkey: Vec<u8>,
    author_pubkey_hex: String,
    recipients_pubkey_hex: Vec<String>,
    now_secs: u64,
    opts: SendOptions,
) -> CouraResult<Vec<WrappedForRecipient>> {
    message_mod::send_direct_message(
        &content,
        &author_privkey,
        &author_pubkey_hex,
        &recipients_pubkey_hex,
        now_secs,
        &opts,
    )
}

// Main entry point for receiving: unwraps a received gift wrap, applies the NIP-59
// anti-impersonation check, returns the plaintext message.
pub fn coura_receive_direct_message(
    gift_wrap: Event,
    recipient_privkey: Vec<u8>,
) -> CouraResult<DecryptedMessage> {
    message_mod::receive_direct_message(&gift_wrap, &recipient_privkey)
}

// NIP-59 Gift Wrap (low level, for kinds other than 14)
// For wrapping an event of another kind (call signaling, kind=5 delete, kind=7 reaction…). The
// caller provides a full Rumor rather than just text.

pub fn coura_wrap_rumor(
    rumor: nip59_mod::Rumor,
    author_privkey: Vec<u8>,
    recipient_pubkey_hex: String,
    now_secs: u64,
    ephemeral: bool,
) -> CouraResult<Event> {
    if ephemeral {
        nip59_mod::wrap_ephemeral(&rumor, &author_privkey, &recipient_pubkey_hex, now_secs)
    } else {
        nip59_mod::wrap(&rumor, &author_privkey, &recipient_pubkey_hex, now_secs)
    }
}

pub fn coura_unwrap_gift(
    gift_wrap: Event,
    recipient_privkey: Vec<u8>,
) -> CouraResult<nip59_mod::Rumor> {
    nip59_mod::unwrap(&gift_wrap, &recipient_privkey)
}

// Rumor re-export for the UDL.
pub use crate::crypto::nip59::Rumor;

// NIP-44 v2 free functions (alongside the Nip44 type), easier to call from Kotlin without
// instantiating Nip44() every time

pub fn coura_nip44_encrypt(
    plaintext: String,
    sender_privkey_hex: String,
    recipient_pubkey_hex: String,
) -> CouraResult<String> {
    let n = nip44_mod::Nip44::new();
    n.encrypt(plaintext, sender_privkey_hex, recipient_pubkey_hex)
}

// Post-quantum gift-wrap envelope (crypto/envelope.rs, CRYPTO_SPEC §5.5).
pub fn coura_envelope_kem_public(account_sk: Vec<u8>) -> CouraResult<Vec<u8>> {
    let sk = zeroize::Zeroizing::new(key32(&account_sk)?);
    Ok(crate::crypto::envelope::kem_public(&sk))
}

// kem_pk empty: plain NIP-44.
pub fn coura_envelope_encrypt(plaintext: String, sender_sk: Vec<u8>, recipient_pubkey_hex: String, kem_pk: Vec<u8>) -> CouraResult<String> {
    let sk = zeroize::Zeroizing::new(key32(&sender_sk)?);
    let kem = if kem_pk.is_empty() { None } else { Some(kem_pk.as_slice()) };
    crate::crypto::envelope::encrypt(plaintext.as_bytes(), &sk, &recipient_pubkey_hex, kem)
}

pub fn coura_envelope_decrypt(content: String, recipient_sk: Vec<u8>, sender_pubkey_hex: String) -> CouraResult<String> {
    let sk = zeroize::Zeroizing::new(key32(&recipient_sk)?);
    let plain = crate::crypto::envelope::decrypt(&content, &sk, &sender_pubkey_hex)?;
    String::from_utf8(plain).map_err(|_| CouraError::InvalidFormat)
}

pub fn coura_nip44_decrypt(
    ciphertext_b64: String,
    recipient_privkey_hex: String,
    sender_pubkey_hex: String,
) -> CouraResult<String> {
    let n = nip44_mod::Nip44::new();
    n.decrypt(ciphertext_b64, recipient_privkey_hex, sender_pubkey_hex)
}

// NIP-65 relays, NIP-17 (kind=10050), signed bootstrap
// Re-exports of the types used in the signatures.
pub use crate::nostr::relay::{RelayInfo, RelayMarker};

// Checks that a URL looks like an acceptable Nostr relay endpoint (wss:// or ws://, no control
// characters, non-empty host).
pub fn coura_is_valid_relay_url(url: String) -> bool {
    crate::nostr::relay::is_valid_relay_url(&url)
}

// NIP-65: builds an unsigned kind=10002 event listing a user's preferred relays. Sign it afterwards
// with sign_event (or its wrapper).
pub fn coura_build_nip65_relay_list(
    relays: Vec<RelayInfo>,
    author_pubkey_hex: String,
    now_secs: u64,
) -> CouraResult<UnsignedEvent> {
    crate::nostr::relay::build_nip65_relay_list(&relays, &author_pubkey_hex, now_secs)
}

// NIP-65: parses a kind=10002 event received from a relay to get a contact's preferred relays.
// Silently ignores malformed tags (forward-compatible), rejects the whole event if the kind does
// not match.
pub fn coura_parse_nip65_relay_list(event: Event) -> CouraResult<Vec<RelayInfo>> {
    crate::nostr::relay::parse_nip65_relay_list(&event)
}

// NIP-17: builds an unsigned kind=10050 event listing the relays where the user receives DMs
// (kind=1059 gift wraps). Sign it afterwards.
pub fn coura_build_nip17_dm_relays(
    urls: Vec<String>,
    author_pubkey_hex: String,
    now_secs: u64,
) -> CouraResult<UnsignedEvent> {
    crate::nostr::relay::build_nip17_dm_relays(&urls, &author_pubkey_hex, now_secs)
}

// NIP-17: parses a kind=10050 event received from a contact, to know which relays to send their
// gift wraps to.
pub fn coura_parse_nip17_dm_relays(event: Event) -> CouraResult<Vec<String>> {
    crate::nostr::relay::parse_nip17_dm_relays(&event)
}

// Signed bootstrap: checks that a bootstrap event is signed by the trusted key hardcoded in the
// app. Combines:
//   (a) Schnorr signature check
//   (b) id consistency (protects against changes after signing)
//   (c) event.pubkey == trusted_pubkey_hex
// On success, returns the bootstrap relay list ready to use.
pub fn coura_verify_bootstrap_from_trusted(
    bootstrap_event: Event,
    trusted_pubkey_hex: String,
) -> CouraResult<Vec<RelayInfo>> {
    crate::nostr::relay::verify_bootstrap_from_trusted(&bootstrap_event, &trusted_pubkey_hex)
}

// Storage (callback interface: the platform implements, the core calls)
// Trait re-export so UniFFI finds it at the crate root.
pub use crate::storage::{KeyValueStore, StorageError};

// Files: streaming encryption + Blossom + SSRF
// Three exposed surfaces:
//   1. Streaming encryption as UDL interfaces (mutable objects: the state advances on every
//      seal_chunk/open_chunk)
//   2. Blossom authorization: free functions + parameters dictionary
//   3. SSRF protection: free functions

pub use crate::files::{
    AuthorizationParams as FileAuthorizationParams, BlossomAction, SafeBlossomUrl,
    UrlSafetyError,
};

// FFI wrapper for FileHeader: simple dictionary + the 16-byte blob ready to write at the start of
// the stream.
#[derive(Debug, Clone)]
pub struct FileHeaderFfi {
    pub nonce_prefix: Vec<u8>,
    pub chunk_size: u32,
    pub serialized: Vec<u8>,
}

fn file_header_to_ffi(h: &crate::files::FileHeader) -> FileHeaderFfi {
    FileHeaderFfi {
        nonce_prefix: h.nonce_prefix.to_vec(),
        chunk_size: h.chunk_size,
        serialized: h.to_bytes().to_vec(),
    }
}

pub fn coura_file_header_from_bytes(bytes: Vec<u8>) -> CouraResult<FileHeaderFfi> {
    let h = crate::files::FileHeader::from_bytes(&bytes)?;
    Ok(file_header_to_ffi(&h))
}

// FileEncryptor exposed as a UDL interface. The mutable state lives in Rust inside a Mutex. The app
// holds an Arc<FileEncryptorFfi> and calls its methods. Drop → zeroizes the key.
pub struct FileEncryptorFfi {
    inner: std::sync::Mutex<crate::files::FileEncryptor>,
}

impl FileEncryptorFfi {
    pub fn seal_chunk(&self, plaintext: Vec<u8>, is_last: bool) -> CouraResult<Vec<u8>> {
        self.inner.lock().unwrap().seal_chunk(&plaintext, is_last)
    }

    pub fn is_finished(&self) -> bool {
        self.inner.lock().unwrap().is_finished()
    }
}

#[derive(Clone)]
pub struct FileEncryptorInit {
    pub encryptor: std::sync::Arc<FileEncryptorFfi>,
    pub header: FileHeaderFfi,
}

#[derive(Clone)]
pub struct FileEncryptorInitWithKey {
    pub encryptor: std::sync::Arc<FileEncryptorFfi>,
    pub header: FileHeaderFfi,
    // 32 bytes: encrypt it right away (NIP-44 to the recipient), then forget it. After that the key
    // only exists inside the encryptor, zeroized on Drop.
    pub file_key: Vec<u8>,
}

pub fn coura_file_encryptor_new(
    key: Vec<u8>,
    chunk_size: u32,
) -> CouraResult<FileEncryptorInit> {
    if key.len() != 32 {
        return Err(CouraError::InvalidKey);
    }
    let mut key_arr = [0u8; 32];
    key_arr.copy_from_slice(&key);
    let (enc, header) = crate::files::FileEncryptor::new(key_arr, chunk_size)?;
    Ok(FileEncryptorInit {
        encryptor: std::sync::Arc::new(FileEncryptorFfi {
            inner: std::sync::Mutex::new(enc),
        }),
        header: file_header_to_ffi(&header),
    })
}

pub fn coura_file_encryptor_new_with_random_key(
    chunk_size: u32,
) -> CouraResult<FileEncryptorInitWithKey> {
    let (enc, key, header) =
        crate::files::FileEncryptor::new_with_random_key(chunk_size)?;
    Ok(FileEncryptorInitWithKey {
        encryptor: std::sync::Arc::new(FileEncryptorFfi {
            inner: std::sync::Mutex::new(enc),
        }),
        header: file_header_to_ffi(&header),
        file_key: key.to_vec(),
    })
}

// Matching FileDecryptor.
pub struct FileDecryptorFfi {
    inner: std::sync::Mutex<crate::files::FileDecryptor>,
}

impl FileDecryptorFfi {
    pub fn open_chunk(
        &self,
        ciphertext_with_tag: Vec<u8>,
        is_last: bool,
    ) -> CouraResult<Vec<u8>> {
        self.inner
            .lock()
            .unwrap()
            .open_chunk(&ciphertext_with_tag, is_last)
    }

    pub fn is_finished(&self) -> bool {
        self.inner.lock().unwrap().is_finished()
    }
}

pub fn coura_file_decryptor_new(
    key: Vec<u8>,
    header: FileHeaderFfi,
) -> CouraResult<std::sync::Arc<FileDecryptorFfi>> {
    if key.len() != 32 {
        return Err(CouraError::InvalidKey);
    }
    if header.nonce_prefix.len() != 8 {
        return Err(CouraError::InvalidFormat);
    }
    let mut key_arr = [0u8; 32];
    key_arr.copy_from_slice(&key);
    let mut prefix_arr = [0u8; 8];
    prefix_arr.copy_from_slice(&header.nonce_prefix);
    let internal_header = crate::files::FileHeader {
        nonce_prefix: prefix_arr,
        chunk_size: header.chunk_size,
    };
    let dec = crate::files::FileDecryptor::from_header(key_arr, &internal_header);
    Ok(std::sync::Arc::new(FileDecryptorFfi {
        inner: std::sync::Mutex::new(dec),
    }))
}

// Streaming SHA-256 BlobHasher. The internal Sha256 needs `self` by value for finalize → stored as
// Option<Hasher> and `take()`n at finalize. A second call after finalize → explicit error.
pub struct BlobHasherFfi {
    inner: std::sync::Mutex<Option<crate::files::BlobHasher>>,
}

impl BlobHasherFfi {
    pub fn update(&self, chunk: Vec<u8>) -> CouraResult<()> {
        let mut guard = self.inner.lock().unwrap();
        match guard.as_mut() {
            Some(h) => {
                h.update(&chunk);
                Ok(())
            }
            None => Err(CouraError::Internal("hasher already finalized".into())),
        }
    }

    pub fn finalize_hex(&self) -> CouraResult<String> {
        let mut guard = self.inner.lock().unwrap();
        match guard.take() {
            Some(h) => Ok(h.finalize_hex()),
            None => Err(CouraError::Internal("hasher already finalized".into())),
        }
    }

    pub fn finalize_bytes(&self) -> CouraResult<Vec<u8>> {
        let mut guard = self.inner.lock().unwrap();
        match guard.take() {
            Some(h) => Ok(h.finalize().to_vec()),
            None => Err(CouraError::Internal("hasher already finalized".into())),
        }
    }
}

pub fn coura_blob_hasher_new() -> std::sync::Arc<BlobHasherFfi> {
    std::sync::Arc::new(BlobHasherFfi {
        inner: std::sync::Mutex::new(Some(crate::files::BlobHasher::new())),
    })
}

pub fn coura_blob_hash_hex(bytes: Vec<u8>) -> String {
    crate::files::blob_hash_hex(&bytes)
}

// Blossom: authorization building.
pub fn coura_blossom_build_authorization(
    action: BlossomAction,
    params: FileAuthorizationParams,
    author_pubkey_hex: String,
    author_privkey: Vec<u8>,
    created_at_secs: u64,
    expiration_secs: u64,
) -> CouraResult<String> {
    crate::files::build_authorization_header_value(
        action,
        &params,
        &author_pubkey_hex,
        &author_privkey,
        created_at_secs,
        expiration_secs,
    )
}

pub fn coura_blossom_decode_authorization(value: String) -> CouraResult<String> {
    crate::files::decode_authorization_header_value(&value)
}

// SSRF: URL and IP validation.
pub fn coura_check_blossom_url_safe(url: String) -> Result<SafeBlossomUrl, UrlSafetyError> {
    crate::files::check_blossom_url_safe(&url)
}

// Takes the IP in standard form (v4 dot-quad or v6 hex-colon). The platform turns its IpAddr into a
// string before calling. Malformed IP → false as a precaution (never true on dubious input).
pub fn coura_is_ip_allowed_for_public_use(ip_string: String) -> bool {
    match ip_string.parse::<std::net::IpAddr>() {
        Ok(ip) => crate::files::is_ip_allowed_for_public_use(ip),
        Err(_) => false,
    }
}

// ── Signal sessions through libsignal (see session/mod.rs) ─────────────────────────────────────

use crate::session::{self as ls, LsBundle, LsCiphertext, SessionResult};

pub fn coura_ls_init_keys(store: Box<dyn KeyValueStore>, ns: String, now_ms: u64) -> SessionResult<()> {
    ls::init_keys(&*store, &ns, now_ms)
}

pub fn coura_ls_bundle(store: Box<dyn KeyValueStore>, ns: String) -> SessionResult<LsBundle> {
    ls::bundle(&*store, &ns)
}

pub fn coura_ls_verify_bundle(bundle: LsBundle) -> SessionResult<()> {
    ls::verify_bundle(&bundle)
}

pub fn coura_ls_identity_public(store: Box<dyn KeyValueStore>, ns: String) -> SessionResult<Vec<u8>> {
    ls::identity_public(&*store, &ns)
}

pub fn coura_ls_has_session(store: Box<dyn KeyValueStore>, ns: String, peer: String) -> SessionResult<bool> {
    ls::has_session(&*store, &ns, &peer)
}

pub fn coura_ls_encrypt(
    store: Box<dyn KeyValueStore>, ns: String, local: String, peer: String,
    bundle: Option<LsBundle>, plaintext: Vec<u8>, now_ms: u64,
) -> SessionResult<LsCiphertext> {
    ls::encrypt(&*store, &ns, &local, &peer, bundle.as_ref(), &plaintext, now_ms)
}

pub fn coura_ls_decrypt(
    store: Box<dyn KeyValueStore>, ns: String, local: String, peer: String, prekey: bool, body: Vec<u8>,
) -> SessionResult<Vec<u8>> {
    ls::decrypt(&*store, &ns, &local, &peer, prekey, &body)
}

pub fn coura_ls_session_id(store: Box<dyn KeyValueStore>, ns: String, peer: String) -> SessionResult<Option<Vec<u8>>> {
    ls::session_id(&*store, &ns, &peer)
}

pub fn coura_ls_reset_session(store: Box<dyn KeyValueStore>, ns: String, peer: String) -> SessionResult<()> {
    ls::reset_session(&*store, &ns, &peer)
}

pub fn coura_ls_forget_peer(store: Box<dyn KeyValueStore>, ns: String, peer: String) -> SessionResult<()> {
    ls::forget_peer(&*store, &ns, &peer)
}

pub fn coura_ls_peer_identity(store: Box<dyn KeyValueStore>, ns: String, peer: String) -> SessionResult<Option<Vec<u8>>> {
    ls::peer_identity(&*store, &ns, &peer)
}

pub fn coura_ls_safety_number(local_id: String, local_key: Vec<u8>, remote_id: String, remote_key: Vec<u8>) -> SessionResult<String> {
    ls::safety_number(&local_id, &local_key, &remote_id, &remote_key)
}

pub fn coura_ls_group_distribution(store: Box<dyn KeyValueStore>, ns: String, me: String, group_id: String) -> SessionResult<Vec<u8>> {
    ls::group_distribution(&*store, &ns, &me, &group_id)
}

pub fn coura_ls_group_rotate(store: Box<dyn KeyValueStore>, ns: String, me: String, group_id: String) -> SessionResult<Vec<u8>> {
    ls::group_rotate(&*store, &ns, &me, &group_id)
}

pub fn coura_ls_group_process_distribution(store: Box<dyn KeyValueStore>, ns: String, group_id: String, sender: String, skdm: Vec<u8>) -> SessionResult<()> {
    ls::group_process_distribution(&*store, &ns, &group_id, &sender, &skdm)
}

pub fn coura_ls_group_has_sender(store: Box<dyn KeyValueStore>, ns: String, group_id: String, sender: String) -> SessionResult<bool> {
    ls::group_has_sender(&*store, &ns, &group_id, &sender)
}

pub fn coura_ls_group_encrypt(store: Box<dyn KeyValueStore>, ns: String, me: String, group_id: String, plaintext: Vec<u8>) -> SessionResult<Vec<u8>> {
    ls::group_encrypt(&*store, &ns, &me, &group_id, &plaintext)
}

pub fn coura_ls_group_decrypt(store: Box<dyn KeyValueStore>, ns: String, group_id: String, sender: String, body: Vec<u8>) -> SessionResult<Vec<u8>> {
    ls::group_decrypt(&*store, &ns, &group_id, &sender, &body)
}

pub fn coura_ls_group_forget(store: Box<dyn KeyValueStore>, ns: String, me: String, group_id: String, members: Vec<String>) -> SessionResult<()> {
    ls::group_forget(&*store, &ns, &me, &group_id, &members)
}

pub fn coura_ls_group_forget_senders(store: Box<dyn KeyValueStore>, ns: String, group_id: String, senders: Vec<String>) -> SessionResult<()> {
    ls::group_forget_senders(&*store, &ns, &group_id, &senders)
}

#[cfg(test)]
mod files_ffi_tests {
    use super::*;

    #[test]
    fn end_to_end_files_via_ffi() {
        let init = coura_file_encryptor_new_with_random_key(1024).unwrap();
        let key = init.file_key.clone();

        let chunk0 = vec![0xAAu8; 1024];
        let chunk1 = vec![0xBBu8; 1024];
        let chunk2 = vec![0xCCu8; 500];

        let s0 = init.encryptor.seal_chunk(chunk0.clone(), false).unwrap();
        let s1 = init.encryptor.seal_chunk(chunk1.clone(), false).unwrap();
        let s2 = init.encryptor.seal_chunk(chunk2.clone(), true).unwrap();
        assert!(init.encryptor.is_finished());

        let dec = coura_file_decryptor_new(key, init.header.clone()).unwrap();
        assert_eq!(dec.open_chunk(s0, false).unwrap(), chunk0);
        assert_eq!(dec.open_chunk(s1, false).unwrap(), chunk1);
        assert_eq!(dec.open_chunk(s2, true).unwrap(), chunk2);
        assert!(dec.is_finished());
    }

    #[test]
    fn header_bytes_roundtrip_via_ffi() {
        let init = coura_file_encryptor_new_with_random_key(4096).unwrap();
        assert_eq!(init.header.serialized.len(), 16);
        let parsed = coura_file_header_from_bytes(init.header.serialized.clone()).unwrap();
        assert_eq!(parsed.nonce_prefix, init.header.nonce_prefix);
        assert_eq!(parsed.chunk_size, init.header.chunk_size);
    }

    #[test]
    fn wrong_key_length_rejected() {
        assert!(matches!(
            coura_file_encryptor_new(vec![0u8; 16], 1024),
            Err(CouraError::InvalidKey)
        ));
    }

    #[test]
    fn blob_hasher_ffi_streaming_matches_oneshot() {
        let hasher = coura_blob_hasher_new();
        hasher.update(b"Hello ".to_vec()).unwrap();
        hasher.update(b"Blossom".to_vec()).unwrap();
        let hex1 = hasher.finalize_hex().unwrap();
        let hex2 = coura_blob_hash_hex(b"Hello Blossom".to_vec());
        assert_eq!(hex1, hex2);
    }

    #[test]
    fn blob_hasher_finalize_twice_fails() {
        let hasher = coura_blob_hasher_new();
        hasher.update(b"data".to_vec()).unwrap();
        let _ = hasher.finalize_hex().unwrap();
        assert!(hasher.finalize_hex().is_err());
        assert!(hasher.update(b"more".to_vec()).is_err());
    }

    #[test]
    fn blossom_authorization_via_ffi() {
        use crate::nostr::keys::generate_random_identity;
        let identity = generate_random_identity().unwrap();
        let hash = coura_blob_hash_hex(b"file content".to_vec());
        let params = FileAuthorizationParams {
            content: "Upload Blob".into(),
            blob_hashes_hex: vec![hash.clone()],
            server_domains: vec![],
        };
        let auth = coura_blossom_build_authorization(
            BlossomAction::Upload,
            params,
            identity.pubkey_hex.clone(),
            identity.privkey.clone(),
            1_700_000_000,
            1_700_000_060,
        )
        .unwrap();
        let json = coura_blossom_decode_authorization(auth).unwrap();
        assert!(json.contains(&hash));
        assert!(json.contains(r#""kind":24242"#));
    }

    #[test]
    fn ssrf_ffi_blocks_private_ips() {
        assert!(!coura_is_ip_allowed_for_public_use("127.0.0.1".into()));
        assert!(!coura_is_ip_allowed_for_public_use("169.254.169.254".into()));
        assert!(!coura_is_ip_allowed_for_public_use("::1".into()));
        assert!(!coura_is_ip_allowed_for_public_use("192.168.1.1".into()));
        assert!(coura_is_ip_allowed_for_public_use("8.8.8.8".into()));
        assert!(coura_is_ip_allowed_for_public_use(
            "2606:4700:4700::1111".into()
        ));
        assert!(!coura_is_ip_allowed_for_public_use("not-an-ip".into()));
    }

    #[test]
    fn ssrf_ffi_url_check() {
        assert!(coura_check_blossom_url_safe("https://cdn.example.com".into()).is_ok());
        assert!(coura_check_blossom_url_safe("https://127.0.0.1/x".into()).is_err());
        assert!(coura_check_blossom_url_safe("javascript:alert(1)".into()).is_err());
    }
}

#[cfg(test)]
mod tests {
    // Behavior tests live in the implementation modules (nip44::tests, keys::tests, message::tests,
    // event::tests). Here only checks that the UniFFI-friendly wrappers reject malformed input as
    // expected.
    use super::*;

    #[test]
    fn generate_coura_id_rejects_wrong_length() {
        assert!(matches!(
            coura_generate_coura_id(vec![0u8; 16]),
            Err(CouraError::InvalidKey)
        ));
        assert!(matches!(
            coura_generate_coura_id(vec![0u8; 64]),
            Err(CouraError::InvalidKey)
        ));
        assert!(coura_generate_coura_id(vec![0u8; 32]).is_ok());
    }

    #[test]
    fn sign_schnorr_wrapper_rejects_wrong_hash_length() {
        let id = keys_mod::generate_random_identity().unwrap();
        assert!(matches!(
            coura_sign_schnorr(vec![0u8; 16], id.privkey.clone()),
            Err(CouraError::InvalidFormat)
        ));
        assert!(coura_sign_schnorr(vec![0u8; 32], id.privkey).is_ok());
    }

    #[test]
    fn verify_schnorr_wrapper_returns_false_for_wrong_lengths() {
        // Wrong length anywhere → false (no panic, no noisy error, just a failed check).
        assert!(!coura_verify_schnorr(
            vec![0u8; 16],
            vec![0u8; 64],
            vec![0u8; 32]
        ));
        assert!(!coura_verify_schnorr(
            vec![0u8; 32],
            vec![0u8; 63],
            vec![0u8; 32]
        ));
        assert!(!coura_verify_schnorr(
            vec![0u8; 32],
            vec![0u8; 64],
            vec![0u8; 31]
        ));
    }

    #[test]
    fn end_to_end_via_bindings() {
        // Full round trip using ONLY the UniFFI wrappers, as Kotlin does.
        let alice = coura_generate_random_identity().unwrap();
        let bob = coura_generate_random_identity().unwrap();

        let opts = SendOptions {
            subject: Some("test binding".into()),
            reply_to_event_id: None,
            ephemeral: false,
            include_self: false,
        };

        let wraps = coura_send_direct_message(
            "Hello via UniFFI".into(),
            alice.privkey.clone(),
            alice.pubkey_hex.clone(),
            vec![bob.pubkey_hex.clone()],
            1700000000,
            opts,
        )
        .unwrap();
        assert_eq!(wraps.len(), 1);

        // Serialize → deserialize → verify → receive: the full cycle an event goes through between
        // the sending app and the receiving app.
        let json = coura_event_to_json(wraps[0].wrapped_event.clone());
        let event = coura_event_from_json(json).unwrap();
        assert!(coura_verify_event(event.clone()).unwrap());

        let msg = coura_receive_direct_message(event, bob.privkey).unwrap();
        assert_eq!(msg.content, "Hello via UniFFI");
        assert_eq!(msg.author_pubkey_hex, alice.pubkey_hex);
        assert_eq!(msg.subject, Some("test binding".into()));
    }
}

// Password encryption
pub fn coura_argon2id_hash(password: String, salt: Vec<u8>) -> CouraResult<Vec<u8>> {
    crate::crypto::password_crypto::argon2id_hash(&password, &salt)
}

pub fn coura_password_encrypt(password: String, plaintext: Vec<u8>) -> CouraResult<Vec<u8>> {
    crate::crypto::password_crypto::password_encrypt(&password, &plaintext)
}

pub fn coura_password_decrypt(password: String, blob: Vec<u8>) -> CouraResult<Vec<u8>> {
    crate::crypto::password_crypto::password_decrypt(&password, &blob)
}

// Streaming password encryption (CPA2), see crypto::password_crypto for the format and guarantees.
// Same mutable state in a Mutex as a regular FileEncryptorFfi/FileDecryptorFfi; only the
// construction differs (password instead of a key).
pub struct PasswordFileEncryptorFfi {
    inner: std::sync::Mutex<crate::crypto::password_crypto::PasswordFileEncryptor>,
}

impl PasswordFileEncryptorFfi {
    pub fn seal_chunk(&self, plaintext: Vec<u8>, is_last: bool) -> CouraResult<Vec<u8>> {
        self.inner.lock().unwrap().seal_chunk(&plaintext, is_last)
    }

    pub fn is_finished(&self) -> bool {
        self.inner.lock().unwrap().is_finished()
    }
}

#[derive(Clone)]
pub struct PasswordFileEncryptorInit {
    pub encryptor: std::sync::Arc<PasswordFileEncryptorFfi>,
    // Full CPA2 header (36 bytes), ready to write as is at the start of the file; the salt and the
    // derived key exist nowhere else on the app side.
    pub header: Vec<u8>,
}

pub fn coura_password_file_encryptor_new(
    password: String,
    chunk_size: u32,
) -> CouraResult<PasswordFileEncryptorInit> {
    let (enc, header) =
        crate::crypto::password_crypto::PasswordFileEncryptor::new(&password, chunk_size)?;
    Ok(PasswordFileEncryptorInit {
        encryptor: std::sync::Arc::new(PasswordFileEncryptorFfi {
            inner: std::sync::Mutex::new(enc),
        }),
        header,
    })
}

pub struct PasswordFileDecryptorFfi {
    inner: std::sync::Mutex<crate::crypto::password_crypto::PasswordFileDecryptor>,
}

impl PasswordFileDecryptorFfi {
    pub fn open_chunk(&self, ciphertext_with_tag: Vec<u8>, is_last: bool) -> CouraResult<Vec<u8>> {
        self.inner
            .lock()
            .unwrap()
            .open_chunk(&ciphertext_with_tag, is_last)
    }

    pub fn is_finished(&self) -> bool {
        self.inner.lock().unwrap().is_finished()
    }
}

pub fn coura_password_file_decryptor_new(
    password: String,
    header: Vec<u8>,
) -> CouraResult<std::sync::Arc<PasswordFileDecryptorFfi>> {
    let dec = crate::crypto::password_crypto::PasswordFileDecryptor::from_header(&password, &header)?;
    Ok(std::sync::Arc::new(PasswordFileDecryptorFfi {
        inner: std::sync::Mutex::new(dec),
    }))
}

// Link invitations
// See the invite module for the full flow.

#[derive(Debug, Clone)]
pub struct InviteInitFfi {
    pub eph_priv: Vec<u8>,
    pub eph_pub_hex: String,
    pub token: String,
    pub link: String,
    pub channel_tag: String,
}

#[derive(Debug, Clone)]
pub struct InviteParsedFfi {
    pub eph_pub_hex: String,
    pub channel_tag: String,
}

#[derive(Debug, Clone)]
pub struct InviteSealedFfi {
    pub sealed: String,
    pub reply_secret: Vec<u8>,
    pub reply_tag: String,
}

#[derive(Debug, Clone)]
pub struct InviteOpenedFfi {
    pub payload: Vec<u8>,
    pub reply_secret: Vec<u8>,
    pub reply_tag: String,
}

fn key32(bytes: &[u8]) -> CouraResult<[u8; 32]> {
    if bytes.len() != 32 {
        return Err(CouraError::InvalidKey);
    }
    let mut arr = [0u8; 32];
    arr.copy_from_slice(bytes);
    Ok(arr)
}

fn secret32(bytes: &[u8]) -> CouraResult<crate::platform::SecretKey32> {
    crate::platform::SecretKey32::from_slice(bytes).ok_or(CouraError::InvalidKey)
}

pub fn coura_invite_generate() -> InviteInitFfi {
    let inv = crate::invite::generate();
    InviteInitFfi {
        eph_priv: inv.eph_priv.to_vec(),
        eph_pub_hex: hex::encode(inv.eph_pub),
        token: inv.token,
        link: inv.link,
        channel_tag: inv.channel_tag,
    }
}

pub fn coura_invite_parse(link_or_token: String) -> CouraResult<InviteParsedFfi> {
    let eph_pub = crate::invite::parse(&link_or_token)?;
    Ok(InviteParsedFfi {
        eph_pub_hex: hex::encode(eph_pub),
        channel_tag: crate::invite::rendezvous_tag(&eph_pub),
    })
}

pub fn coura_invite_seal(eph_pub_hex: String, payload: Vec<u8>) -> CouraResult<InviteSealedFfi> {
    let eph_pub = key32(&hex::decode(eph_pub_hex.trim())?)?;
    let s = crate::invite::seal(&eph_pub, &payload)?;
    Ok(InviteSealedFfi {
        reply_tag: crate::invite::reply_tag(&s.reply_secret),
        reply_secret: s.reply_secret.as_bytes().to_vec(),
        sealed: s.sealed,
    })
}

pub fn coura_invite_open(eph_priv: Vec<u8>, sealed: String) -> CouraResult<InviteOpenedFfi> {
    let sk = zeroize::Zeroizing::new(key32(&eph_priv)?);
    let o = crate::invite::open(&sk, &sealed)?;
    Ok(InviteOpenedFfi {
        reply_tag: crate::invite::reply_tag(&o.reply_secret),
        reply_secret: o.reply_secret.as_bytes().to_vec(),
        payload: o.payload,
    })
}

pub fn coura_invite_reply_seal(reply_secret: Vec<u8>, payload: Vec<u8>) -> CouraResult<String> {
    crate::invite::reply_seal(&secret32(&reply_secret)?, &payload)
}

pub fn coura_invite_reply_open(reply_secret: Vec<u8>, sealed: String) -> CouraResult<Vec<u8>> {
    crate::invite::reply_open(&secret32(&reply_secret)?, &sealed)
}

// Tag under which to publish a link conversation message, now.
pub fn coura_invite_conv_tag(channel_secret: Vec<u8>, now_secs: u64) -> CouraResult<String> {
    let secret = zeroize::Zeroizing::new(key32(&channel_secret)?);
    Ok(crate::invite::conv_tag(&secret, crate::invite::epoch_of(now_secs)))
}

// Tags to watch for a link conversation over the given window.
pub fn coura_invite_conv_tags(
    channel_secret: Vec<u8>,
    now_secs: u64,
    lookback_secs: u64,
) -> CouraResult<Vec<String>> {
    let secret = zeroize::Zeroizing::new(key32(&channel_secret)?);
    Ok(crate::invite::conv_tags(&secret, now_secs, lookback_secs))
}

// Broadcast channels (docs/CHANNELS.md)

// Key pair: channel identity, link key or member pseudonym. secret is secret: store it encrypted.
pub struct ChannelKeyPairFfi {
    pub secret: Vec<u8>,
    pub public_hex: String,
}

pub struct ChannelContentKeysFfi {
    pub enc_key: Vec<u8>,
    pub tag_key: Vec<u8>,
}

pub struct ChannelLinkFfi {
    pub channel_pk_hex: String,
    pub invite_pk_hex: String,
    pub expires_at: u64,
    pub name: String,
    pub wake_id: Vec<u8>,
    pub relays: Vec<String>,
}

pub struct ChannelWrappedFfi {
    pub inner: Event,
    pub outer: Event,
}

fn channel_keypair_ffi(kp: crate::channels::KeyPair) -> ChannelKeyPairFfi {
    ChannelKeyPairFfi {
        secret: kp.secret.to_vec(),
        public_hex: hex::encode(kp.public),
    }
}

fn hex_key32(s: &str) -> CouraResult<[u8; 32]> {
    key32(&hex::decode(s.trim())?)
}

pub fn coura_channel_random_keypair() -> ChannelKeyPairFfi {
    channel_keypair_ffi(crate::channels::random_keypair())
}

pub fn coura_channel_random_content_key() -> Vec<u8> {
    crate::channels::random_content_key().as_bytes().to_vec()
}

pub fn coura_channel_content_keys(content_key: Vec<u8>) -> CouraResult<ChannelContentKeysFfi> {
    let ck = secret32(&content_key)?;
    Ok(ChannelContentKeysFfi {
        enc_key: crate::channels::enc_key(&ck).as_bytes().to_vec(),
        tag_key: crate::channels::tag_key(&ck).as_bytes().to_vec(),
    })
}

pub fn coura_channel_epoch(time_secs: u64) -> u64 {
    crate::channels::epoch_of(time_secs)
}

pub fn coura_channel_tag(tag_key: Vec<u8>, epoch: u64) -> CouraResult<String> {
    Ok(crate::channels::channel_tag(&secret32(&tag_key)?, epoch))
}

pub fn coura_channel_comment_tag(tag_key: Vec<u8>, post_id_hex: String) -> CouraResult<String> {
    Ok(crate::channels::comment_tag(&secret32(&tag_key)?, &hex_key32(&post_id_hex)?))
}

pub fn coura_channel_member_keypair(account_sk: Vec<u8>, channel_pk_hex: String) -> CouraResult<ChannelKeyPairFfi> {
    let sk = zeroize::Zeroizing::new(key32(&account_sk)?);
    Ok(channel_keypair_ffi(crate::channels::member_keypair(&sk, &hex_key32(&channel_pk_hex)?)?))
}

pub fn coura_channel_member_conv(own_sk: Vec<u8>, other_pk_hex: String) -> CouraResult<Vec<u8>> {
    let sk = zeroize::Zeroizing::new(key32(&own_sk)?);
    Ok(crate::channels::member_conv(&sk, &hex_key32(&other_pk_hex)?)?.as_bytes().to_vec())
}

pub fn coura_channel_member_tag(member_conv: Vec<u8>, epoch: u64) -> CouraResult<String> {
    Ok(crate::channels::member_tag(&secret32(&member_conv)?, epoch))
}

pub fn coura_channel_join_tag(invite_pk_hex: String) -> CouraResult<String> {
    Ok(crate::channels::join_tag(&hex_key32(&invite_pk_hex)?))
}

pub fn coura_channel_link_key(invite_pk_hex: String) -> CouraResult<Vec<u8>> {
    Ok(crate::channels::link_key(&hex_key32(&invite_pk_hex)?).as_bytes().to_vec())
}

pub fn coura_channel_backup_key(account_sk: Vec<u8>) -> CouraResult<Vec<u8>> {
    let sk = zeroize::Zeroizing::new(key32(&account_sk)?);
    Ok(crate::channels::backup_key(&sk).as_bytes().to_vec())
}

pub fn coura_channel_backup_d(account_sk: Vec<u8>, part: u32) -> CouraResult<String> {
    let sk = zeroize::Zeroizing::new(key32(&account_sk)?);
    Ok(crate::channels::backup_d(&sk, part))
}

pub fn coura_channel_fingerprint(channel_pk_hex: String) -> CouraResult<String> {
    Ok(crate::channels::fingerprint(&hex_key32(&channel_pk_hex)?))
}

pub fn coura_channel_link_encode(link: ChannelLinkFfi) -> CouraResult<String> {
    crate::channels::ChannelLink {
        channel_pk: hex_key32(&link.channel_pk_hex)?,
        invite_pk: hex_key32(&link.invite_pk_hex)?,
        expires_at: link.expires_at,
        name: link.name,
        wake_id: link.wake_id,
        relays: link.relays,
    }
    .to_link()
}

pub fn coura_channel_link_parse(link_or_token: String) -> CouraResult<ChannelLinkFfi> {
    let l = crate::channels::ChannelLink::parse(&link_or_token)?;
    Ok(ChannelLinkFfi {
        channel_pk_hex: hex::encode(l.channel_pk),
        invite_pk_hex: hex::encode(l.invite_pk),
        expires_at: l.expires_at,
        name: l.name,
        wake_id: l.wake_id,
        relays: l.relays,
    })
}

#[allow(clippy::too_many_arguments)]
pub fn coura_channel_wrap(
    signing_sk: Vec<u8>,
    content: String,
    created_at: u64,
    published_at: u64,
    conv_key: Vec<u8>,
    tag: String,
    expiration: Option<u64>,
    kem_ct: Option<Vec<u8>>,
    staff_tag_key: Option<Vec<u8>>,
    pow_bits: u8,
) -> CouraResult<ChannelWrappedFfi> {
    let staff = match staff_tag_key { Some(k) => Some(secret32(&k)?), None => None };
    let sk = zeroize::Zeroizing::new(key32(&signing_sk)?);
    let w = crate::channels::wrap(&crate::channels::WrapParams {
        signing_sk: &sk,
        content: &content,
        created_at,
        published_at,
        conv_key: &secret32(&conv_key)?,
        tag: &tag,
        expiration,
        kem_ct: kem_ct.as_deref(),
        staff_tag_key: staff.as_ref(),
        pow_bits,
    })?;
    Ok(ChannelWrappedFfi { inner: w.inner, outer: w.outer })
}

pub fn coura_channel_unwrap(outer: Event, conv_key: Vec<u8>) -> CouraResult<Event> {
    crate::channels::unwrap(&outer, &secret32(&conv_key)?)
}

pub fn coura_channel_backup_event(account_sk: Vec<u8>, part: u32, plaintext: String, created_at: u64) -> CouraResult<Event> {
    let sk = zeroize::Zeroizing::new(key32(&account_sk)?);
    crate::channels::backup_event(&sk, part, &plaintext, created_at)
}

pub fn coura_channel_backup_open(account_sk: Vec<u8>, part: u32, event: Event) -> CouraResult<String> {
    let sk = zeroize::Zeroizing::new(key32(&account_sk)?);
    crate::channels::backup_open(&sk, part, &event)
}

pub fn coura_channel_public_key(secret: Vec<u8>) -> CouraResult<String> {
    let sk = zeroize::Zeroizing::new(key32(&secret)?);
    Ok(hex::encode(crate::channels::public_key(&sk)?))
}

// NIP-09 deletion of an item's outer event, signed with that event's derived key.
pub fn coura_channel_deletion(
    signing_sk: Vec<u8>,
    inner_id_hex: String,
    outer_id_hex: String,
    created_at: u64,
) -> CouraResult<Event> {
    let sk = zeroize::Zeroizing::new(key32(&signing_sk)?);
    crate::channels::deletion_event(&sk, &hex_key32(&inner_id_hex)?, outer_id_hex.trim(), created_at)
}

// Private key of an item's outer event, to sign its NIP-09 deletion.
pub fn coura_channel_outer_secret(signing_sk: Vec<u8>, inner_id_hex: String) -> CouraResult<Vec<u8>> {
    let sk = zeroize::Zeroizing::new(key32(&signing_sk)?);
    Ok(crate::channels::outer_keypair(&sk, &hex_key32(&inner_id_hex)?)?.secret.to_vec())
}

pub fn coura_channel_seal_join(invite_pk_hex: String, member_sk: Vec<u8>, ts: u64) -> CouraResult<String> {
    let sk = key32(&member_sk)?;
    let member = crate::channels::KeyPair {
        public: crate::channels::public_key(&sk)?,
        secret: zeroize::Zeroizing::new(sk),
    };
    Ok(crate::channels::seal_join(&hex_key32(&invite_pk_hex)?, &member, ts)?.sealed)
}

pub fn coura_channel_seal_leave(channel_pk_hex: String, member_sk: Vec<u8>, ts: u64) -> CouraResult<String> {
    let sk = key32(&member_sk)?;
    let member = crate::channels::KeyPair {
        public: crate::channels::public_key(&sk)?,
        secret: zeroize::Zeroizing::new(sk),
    };
    Ok(crate::channels::seal_leave(&hex_key32(&channel_pk_hex)?, &member, ts)?.sealed)
}

pub struct ChannelJoinFfi {
    pub member_pk_hex: String,
    // Empty in a leave packet.
    pub kem_pk: Vec<u8>,
    // Signed time of writing; the packet's throwaway key (copies of one packet share it).
    pub ts: u64,
    pub eph_pub_hex: String,
}

// The member who sent the join (or leave) packet, proof checked, with its Kyber key.
pub fn coura_channel_open_join(invite_sk: Vec<u8>, sealed: String) -> CouraResult<ChannelJoinFfi> {
    let sk = zeroize::Zeroizing::new(key32(&invite_sk)?);
    let j = crate::channels::open_join(&sk, &sealed)?;
    Ok(ChannelJoinFfi { member_pk_hex: hex::encode(j.member_pk), kem_pk: j.kem_pk.unwrap_or_default(), ts: j.ts, eph_pub_hex: hex::encode(j.eph_pub) })
}

pub struct ChannelMemberPqFfi {
    // Secret: the creator–member key (encrypts, never used for tags). Store it encrypted.
    pub conv: Vec<u8>,
    pub kem_ct: Vec<u8>,
}

// Creator side: the post-quantum key with a member, from the Kyber key of its join packet.
pub fn coura_channel_member_encapsulate(channel_sk: Vec<u8>, member_pk_hex: String, kem_pk: Vec<u8>) -> CouraResult<ChannelMemberPqFfi> {
    let sk = zeroize::Zeroizing::new(key32(&channel_sk)?);
    let pq = crate::channels::member_encapsulate(&sk, &hex_key32(&member_pk_hex)?, &kem_pk)?;
    Ok(ChannelMemberPqFfi { conv: pq.conv.as_bytes().to_vec(), kem_ct: pq.kem_ct })
}

// Member side: the same key, from the Kyber ciphertext a welcome carries.
pub fn coura_channel_member_decapsulate(member_sk: Vec<u8>, channel_pk_hex: String, kem_ct: Vec<u8>) -> CouraResult<Vec<u8>> {
    let sk = zeroize::Zeroizing::new(key32(&member_sk)?);
    Ok(crate::channels::member_decapsulate(&sk, &hex_key32(&channel_pk_hex)?, &kem_ct)?.as_bytes().to_vec())
}

// Membership attestation (CHANNELS.md §7.4): the creator's signature that member_pk was admitted
// for key generation `generation`.
pub fn coura_channel_attest(channel_sk: Vec<u8>, member_pk_hex: String, generation: u32, joined_day: u64) -> CouraResult<Vec<u8>> {
    let sk = zeroize::Zeroizing::new(key32(&channel_sk)?);
    Ok(crate::channels::attest(&sk, &hex_key32(&member_pk_hex)?, generation, joined_day)?.to_vec())
}

pub fn coura_channel_attest_verify(channel_pk_hex: String, member_pk_hex: String, generation: u32, joined_day: u64, sig: Vec<u8>) -> bool {
    let (Ok(c), Ok(m)) = (hex_key32(&channel_pk_hex), hex_key32(&member_pk_hex)) else { return false };
    let Ok(sig): Result<[u8; 64], _> = sig.try_into() else { return false };
    crate::channels::verify_attest(&c, &m, generation, joined_day, &sig)
}

// Staff outer keys (CHANNELS.md §4.2b): the weekly author a reader asks relays for, and the
// deletion of an item published under it.
pub fn coura_channel_staff_outer_pubkey(staff_pk_hex: String, tag_key: Vec<u8>, epoch: u64) -> CouraResult<String> {
    Ok(hex::encode(crate::channels::staff_outer_pubkey(&hex_key32(&staff_pk_hex)?, &secret32(&tag_key)?, epoch)?))
}

pub fn coura_channel_staff_deletion(signing_sk: Vec<u8>, tag_key: Vec<u8>, epoch: u64, outer_id_hex: String, created_at: u64) -> CouraResult<Event> {
    let sk = zeroize::Zeroizing::new(key32(&signing_sk)?);
    crate::channels::staff_deletion_event(&sk, &secret32(&tag_key)?, epoch, outer_id_hex.trim(), created_at)
}

// The Kyber ciphertext an outer event carries (a welcome), or empty.
pub fn coura_channel_outer_kem_ct(outer: Event) -> CouraResult<Vec<u8>> {
    Ok(crate::channels::outer_kem_ct(&outer)?.unwrap_or_default())
}

#[cfg(test)]
mod channel_ffi_tests {
    use super::*;

    // Creator posts, a reader with the link opens the post; a member joins and gets the same
    // member channel on both sides.
    #[test]
    fn creator_post_and_member_join() {
        let channel = coura_channel_random_keypair();
        let invite = coura_channel_random_keypair();
        let ck = coura_channel_random_content_key();
        let keys = coura_channel_content_keys(ck).unwrap();

        let link = coura_channel_link_encode(ChannelLinkFfi {
            channel_pk_hex: channel.public_hex.clone(),
            invite_pk_hex: invite.public_hex.clone(),
            expires_at: 0,
            name: "Infos".into(),
            wake_id: vec![],
            relays: vec![],
        })
        .unwrap();
        let parsed = coura_channel_link_parse(link).unwrap();
        assert_eq!(parsed.channel_pk_hex, channel.public_hex);

        let tag = coura_channel_tag(keys.tag_key.clone(), coura_channel_epoch(1_790_000_000)).unwrap();
        let w = coura_channel_wrap(channel.secret.clone(), r#"{"t":"post","text":"hi"}"#.into(),
            1_790_000_000, 1_790_000_000, keys.enc_key.clone(), tag, None, None, None, 0).unwrap();
        let inner = coura_channel_unwrap(w.outer.clone(), keys.enc_key.clone()).unwrap();
        assert_eq!(inner.pubkey, channel.public_hex);
        assert!(coura_channel_comment_tag(keys.tag_key, inner.id.clone()).is_ok());
        let outer_sk = coura_channel_outer_secret(channel.secret.clone(), inner.id).unwrap();
        assert_eq!(outer_sk.len(), 32);

        let account = coura_channel_random_keypair();
        let member = coura_channel_member_keypair(account.secret, parsed.channel_pk_hex).unwrap();
        let sealed = coura_channel_seal_join(invite.public_hex, member.secret.clone(), 1_790_000_000).unwrap();
        let joined = coura_channel_open_join(invite.secret, sealed).unwrap();
        assert_eq!(joined.member_pk_hex, member.public_hex);
        let pq = coura_channel_member_encapsulate(channel.secret.clone(), member.public_hex.clone(), joined.kem_pk).unwrap();
        assert_eq!(
            coura_channel_member_decapsulate(member.secret.clone(), channel.public_hex.clone(), pq.kem_ct).unwrap(),
            pq.conv
        );
        assert_eq!(
            coura_channel_member_conv(channel.secret, member.public_hex).unwrap(),
            coura_channel_member_conv(member.secret, channel.public_hex).unwrap()
        );
    }

    #[test]
    fn bad_inputs_are_errors() {
        assert!(coura_channel_content_keys(vec![1; 31]).is_err());
        assert!(coura_channel_link_parse("nope".into()).is_err());
        assert!(coura_channel_member_conv(vec![1; 32], "zz".into()).is_err());
        assert!(coura_channel_open_join(vec![1; 32], "1.x.y".into()).is_err());
    }
}

#[cfg(test)]
mod invite_ffi_tests {
    use super::*;

    // Full flow as the app runs it: link, scanner packet, Signal setup with a key namespace per
    // conversation on each phone, inviter response, then the same channel tag on both sides.
    #[test]
    fn full_link_handshake() {
        use crate::storage::MemoryStorage;
        let alice_kv: Box<dyn KeyValueStore> = Box::new(MemoryStorage::new());
        let bob_kv: Box<dyn KeyValueStore> = Box::new(MemoryStorage::new());
        let now_ms = 1_765_000_000_000;

        // Inviter (Alice): link.
        let inv = coura_invite_generate();

        // Scanner (Bob): dedicated session identity + bundle.
        let parsed = coura_invite_parse(inv.link.clone()).unwrap();
        assert_eq!(parsed.channel_tag, inv.channel_tag);
        crate::session::init_keys(&*bob_kv, "link/b", now_ms).unwrap();
        let bundle = crate::session::bundle(&*bob_kv, "link/b").unwrap();
        let bob_packet = bundle.identity_key.clone();
        let sealed = coura_invite_seal(parsed.eph_pub_hex, bob_packet.clone()).unwrap();

        // Inviter: opens, starts the session with her own dedicated identity.
        let opened = coura_invite_open(inv.eph_priv.clone(), sealed.sealed).unwrap();
        assert_eq!(opened.payload, bob_packet);
        assert_eq!(opened.reply_tag, sealed.reply_tag);
        crate::session::init_keys(&*alice_kv, "link/a", now_ms).unwrap();
        crate::session::verify_bundle(&bundle).unwrap();
        let first = crate::session::encrypt(&*alice_kv, "link/a", "me", "peer", Some(&bundle), b"Alice", now_ms).unwrap();
        assert!(first.prekey);
        let reply = coura_invite_reply_seal(opened.reply_secret.clone(), first.body.clone()).unwrap();

        // Scanner: reads the response and decrypts it, which sets up his session.
        let body = coura_invite_reply_open(sealed.reply_secret.clone(), reply).unwrap();
        let hello = crate::session::decrypt(&*bob_kv, "link/b", "me", "peer", true, &body).unwrap();
        assert_eq!(hello, b"Alice");
        let back = crate::session::encrypt(&*bob_kv, "link/b", "me", "peer", None, b"ack", now_ms).unwrap();
        assert!(!back.prekey);
        assert_eq!(crate::session::decrypt(&*alice_kv, "link/a", "me", "peer", false, &back.body).unwrap(), b"ack");

        // Same permanent channel on both sides (the app derives it from the reply secret).
        assert_eq!(opened.reply_secret, sealed.reply_secret);
        let now = 1_750_000_000;
        let tag = coura_invite_conv_tag(opened.reply_secret.clone(), now).unwrap();
        assert!(coura_invite_conv_tags(sealed.reply_secret, now, 30 * 86400).unwrap().contains(&tag));
    }

    #[test]
    fn rejects_wrong_key_sizes() {
        assert!(coura_invite_open(vec![1; 31], "1.a.b".into()).is_err());
        assert!(coura_invite_reply_seal(vec![1; 33], b"x".to_vec()).is_err());
        assert!(coura_invite_conv_tag(vec![], 0).is_err());
        assert!(coura_invite_seal("abcd".into(), b"x".to_vec()).is_err());
    }
}
