// Signal sessions and group sender keys through Signal's official library (libsignal-protocol).
//
// What libsignal brings: PQXDH session setup (X25519 + Kyber-1024), the Triple Ratchet (Double
// Ratchet + SPQR, post-quantum), sender keys for groups, safety numbers. What stays COURA's: where
// the keys live (the platform KeyValueStore, SQLCipher on Android), how bundles and messages travel
// (Nostr, see the app), and the trust policy.
//
// Namespaces: every key is stored under "ls/<ns>/...". The account uses one namespace; each link
// conversation uses its own, with its own identity, so two links can never be tied together by a
// shared key.
//
// Published bundle: identity, one signed EC prekey and one signed "last resort" Kyber prekey, no
// one-time prekey. A bundle published on a relay is read by everyone, so one-time keys could never
// really be handed out once each (the old "new member only talks to the admin" bug). The Kyber
// key is reused by design; replays of a setup are refused (see mark_kyber_pre_key_used).
//
// libsignal's store traits are async; nothing behind them is (the KeyValueStore is synchronous),
// so every call is driven to completion with a local executor.

use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use futures::executor::block_on;
use libsignal_protocol::{
    group_decrypt as ls_group_decrypt, group_encrypt as ls_group_encrypt, kem, message_decrypt, message_encrypt, process_prekey_bundle,
    process_sender_key_distribution_message, create_sender_key_distribution_message,
    CiphertextMessage, DeviceId, Direction, Fingerprint,
    GenericSignedPreKey, IdentityChange, IdentityKey, IdentityKeyPair, IdentityKeyStore, KeyPair,
    KyberPreKeyId, KyberPreKeyRecord, KyberPreKeyStore, PreKeyBundle, PreKeyId, PreKeyRecord,
    PreKeySignalMessage, PreKeyStore, ProtocolAddress, PublicKey, SenderKeyDistributionMessage,
    SenderKeyMessage,
    SenderKeyRecord, SenderKeyStore, SessionRecord, SessionStore, SignalMessage,
    SignalProtocolError, SignedPreKeyId, SignedPreKeyRecord, SignedPreKeyStore, Timestamp,
};
use rand09::rngs::OsRng;
use rand09::TryRngCore as _;
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::storage::{KeyValueStore, StorageError};

// The single signed EC prekey and Kyber prekey ids. Both are reused for every new contact.
pub const SIGNED_PREKEY_ID: u32 = 1;
pub const KYBER_PREKEY_ID: u32 = 1;
// libsignal wants a registration id; COURA has one device per identity, it only has to be stable.
const REGISTRATION_ID: u32 = 1;
const DEVICE: u8 = 1;

// Errors the app tells apart. Everything else is Failed.
#[derive(Debug, thiserror::Error)]
pub enum SessionError {
    // This exact message was already decrypted (a relay sent it again).
    #[error("duplicate message")]
    Duplicate,
    // No usable session with this peer (never set up, reset, or the unanswered setup grew too old):
    // encrypt again with their bundle.
    #[error("no session")]
    NoSession,
    // A setup made with prekeys this account no longer has, or a replayed setup: an old message.
    #[error("stale setup")]
    StaleSetup,
    // Group message from a sender whose key never reached us (or was replaced).
    #[error("no sender key")]
    NoSenderKey,
    #[error("decryption failed: {0}")]
    Failed(String),
    #[error("internal: {0}")]
    Internal(String),
}

pub type SessionResult<T> = Result<T, SessionError>;

impl From<SignalProtocolError> for SessionError {
    fn from(e: SignalProtocolError) -> Self {
        use SignalProtocolError as E;
        match e {
            E::DuplicatedMessage(..) => SessionError::Duplicate,
            E::SessionNotFound(_) => SessionError::NoSession,
            E::InvalidPreKeyId | E::InvalidSignedPreKeyId | E::InvalidKyberPreKeyId => {
                SessionError::StaleSetup
            }
            E::NoSenderKeyState { .. } => SessionError::NoSenderKey,
            E::ApplicationCallbackError(what, err) => {
                SessionError::Internal(format!("{what}: {err}"))
            }
            other => SessionError::Failed(other.to_string()),
        }
    }
}

fn internal<E: std::fmt::Display>(e: E) -> SessionError {
    SessionError::Internal(e.to_string())
}

fn kv_err(method: &'static str) -> impl FnOnce(StorageError) -> SignalProtocolError {
    SignalProtocolError::for_application_callback(method)
}

fn hex_hash(parts: &[&[u8]]) -> String {
    let mut h = Sha256::new();
    for p in parts {
        h.update((p.len() as u32).to_be_bytes());
        h.update(p);
    }
    hex::encode(h.finalize())
}

fn address(name: &str) -> ProtocolAddress {
    ProtocolAddress::new(name.to_string(), DeviceId::new(DEVICE).expect("device id 1 is valid"))
}

fn millis(now_ms: u64) -> SystemTime {
    SystemTime::UNIX_EPOCH + Duration::from_millis(now_ms)
}

// ── The store: libsignal's traits on top of the platform KeyValueStore ─────────────────────────
//
// Stateless: every instance reads and writes the KeyValueStore directly, so several can be used
// at once (libsignal asks for the session, identity and prekey stores as separate &mut).

pub struct LsStore<'a> {
    kv: &'a dyn KeyValueStore,
    ns: String,
}

impl<'a> LsStore<'a> {
    pub fn new(kv: &'a dyn KeyValueStore, ns: &str) -> Self {
        Self { kv, ns: ns.to_string() }
    }

    fn key(&self, rest: &str) -> String {
        format!("ls/{}/{}", self.ns, rest)
    }

    fn peer_key(&self, kind: &str, a: &ProtocolAddress) -> String {
        self.key(&format!("{kind}/{}", hex_hash(&[a.name().as_bytes()])))
    }

    fn get(&self, k: String, method: &'static str) -> Result<Option<Vec<u8>>, SignalProtocolError> {
        self.kv.get(k).map_err(kv_err(method))
    }

    fn set(&self, k: String, v: Vec<u8>, method: &'static str) -> Result<(), SignalProtocolError> {
        self.kv.set(k, v).map_err(kv_err(method))
    }

    fn del(&self, k: String, method: &'static str) -> Result<(), SignalProtocolError> {
        self.kv.delete(k).map_err(kv_err(method))
    }

    pub fn has_identity(&self) -> SessionResult<bool> {
        Ok(self.get(self.key("identity"), "has_identity")?.is_some())
    }
}

#[async_trait(?Send)]
impl IdentityKeyStore for LsStore<'_> {
    async fn get_identity_key_pair(&self) -> Result<IdentityKeyPair, SignalProtocolError> {
        let bytes = self
            .get(self.key("identity"), "get_identity_key_pair")?
            .ok_or_else(|| SignalProtocolError::InvalidState("get_identity_key_pair", "no identity".into()))?;
        IdentityKeyPair::try_from(bytes.as_slice())
    }

    async fn get_local_registration_id(&self) -> Result<u32, SignalProtocolError> {
        Ok(REGISTRATION_ID)
    }

    async fn save_identity(
        &mut self,
        address: &ProtocolAddress,
        identity: &IdentityKey,
    ) -> Result<IdentityChange, SignalProtocolError> {
        let k = self.peer_key("peer", address);
        let old = self.get(k.clone(), "save_identity")?;
        let new = identity.serialize().to_vec();
        let changed = matches!(&old, Some(o) if *o != new);
        self.set(k, new, "save_identity")?;
        Ok(IdentityChange::from_changed(changed))
    }

    // COURA trusts on first use and accepts a changed identity (a contact who restored their
    // account from the recovery code or reinstalled gets a new one). The safety number screen is
    // where a user checks it.
    async fn is_trusted_identity(
        &self,
        _address: &ProtocolAddress,
        _identity: &IdentityKey,
        _direction: Direction,
    ) -> Result<bool, SignalProtocolError> {
        Ok(true)
    }

    async fn get_identity(&self, address: &ProtocolAddress) -> Result<Option<IdentityKey>, SignalProtocolError> {
        match self.get(self.peer_key("peer", address), "get_identity")? {
            Some(b) => Ok(Some(IdentityKey::decode(&b)?)),
            None => Ok(None),
        }
    }
}

#[async_trait(?Send)]
impl SessionStore for LsStore<'_> {
    async fn load_session(&self, address: &ProtocolAddress) -> Result<Option<SessionRecord>, SignalProtocolError> {
        match self.get(self.peer_key("session", address), "load_session")? {
            Some(b) => Ok(Some(SessionRecord::deserialize(&b)?)),
            None => Ok(None),
        }
    }

    async fn store_session(&mut self, address: &ProtocolAddress, record: &SessionRecord) -> Result<(), SignalProtocolError> {
        self.set(self.peer_key("session", address), record.serialize()?, "store_session")
    }
}

#[async_trait(?Send)]
impl PreKeyStore for LsStore<'_> {
    async fn get_pre_key(&self, id: PreKeyId) -> Result<PreKeyRecord, SignalProtocolError> {
        let b = self
            .get(self.key(&format!("opk/{}", u32::from(id))), "get_pre_key")?
            .ok_or(SignalProtocolError::InvalidPreKeyId)?;
        PreKeyRecord::deserialize(&b)
    }

    async fn save_pre_key(&mut self, id: PreKeyId, record: &PreKeyRecord) -> Result<(), SignalProtocolError> {
        self.set(self.key(&format!("opk/{}", u32::from(id))), record.serialize()?, "save_pre_key")
    }

    async fn remove_pre_key(&mut self, id: PreKeyId) -> Result<(), SignalProtocolError> {
        self.del(self.key(&format!("opk/{}", u32::from(id))), "remove_pre_key")
    }
}

#[async_trait(?Send)]
impl SignedPreKeyStore for LsStore<'_> {
    async fn get_signed_pre_key(&self, id: SignedPreKeyId) -> Result<SignedPreKeyRecord, SignalProtocolError> {
        let b = self
            .get(self.key(&format!("spk/{}", u32::from(id))), "get_signed_pre_key")?
            .ok_or(SignalProtocolError::InvalidSignedPreKeyId)?;
        SignedPreKeyRecord::deserialize(&b)
    }

    async fn save_signed_pre_key(&mut self, id: SignedPreKeyId, record: &SignedPreKeyRecord) -> Result<(), SignalProtocolError> {
        self.set(self.key(&format!("spk/{}", u32::from(id))), record.serialize()?, "save_signed_pre_key")
    }
}

#[async_trait(?Send)]
impl KyberPreKeyStore for LsStore<'_> {
    async fn get_kyber_pre_key(&self, id: KyberPreKeyId) -> Result<KyberPreKeyRecord, SignalProtocolError> {
        let b = self
            .get(self.key(&format!("kpk/{}", u32::from(id))), "get_kyber_pre_key")?
            .ok_or(SignalProtocolError::InvalidKyberPreKeyId)?;
        KyberPreKeyRecord::deserialize(&b)
    }

    async fn save_kyber_pre_key(&mut self, id: KyberPreKeyId, record: &KyberPreKeyRecord) -> Result<(), SignalProtocolError> {
        self.set(self.key(&format!("kpk/{}", u32::from(id))), record.serialize()?, "save_kyber_pre_key")
    }

    // The Kyber key is a "last resort" key, reused for every new contact. A given setup (signed
    // prekey + the initiator's base key) is accepted once: relays hand old setup messages out
    // again, and one whose session was since replaced or reset must not bring it back.
    async fn mark_kyber_pre_key_used(
        &mut self,
        id: KyberPreKeyId,
        ec_prekey_id: SignedPreKeyId,
        base_key: &PublicKey,
    ) -> Result<(), SignalProtocolError> {
        let k = self.key(&format!(
            "kused/{}/{}",
            u32::from(id),
            hex_hash(&[&u32::from(ec_prekey_id).to_be_bytes(), &base_key.serialize()])
        ));
        if self.get(k.clone(), "mark_kyber_pre_key_used")?.is_some() {
            return Err(SignalProtocolError::InvalidKyberPreKeyId);
        }
        self.set(k, vec![1], "mark_kyber_pre_key_used")
    }
}

#[async_trait(?Send)]
impl SenderKeyStore for LsStore<'_> {
    async fn store_sender_key(&mut self, sender: &ProtocolAddress, distribution_id: Uuid, record: &SenderKeyRecord) -> Result<(), SignalProtocolError> {
        let k = sender_key_key(self, sender.name(), distribution_id);
        self.set(k, record.serialize()?, "store_sender_key")
    }

    async fn load_sender_key(&mut self, sender: &ProtocolAddress, distribution_id: Uuid) -> Result<Option<SenderKeyRecord>, SignalProtocolError> {
        let k = sender_key_key(self, sender.name(), distribution_id);
        match self.get(k, "load_sender_key")? {
            Some(b) => Ok(Some(SenderKeyRecord::deserialize(&b)?)),
            None => Ok(None),
        }
    }
}

// ── Account keys and bundle ─────────────────────────────────────────────────────────────────────

// What gets published for others to start a session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LsBundle {
    pub identity_key: Vec<u8>,
    pub signed_prekey_id: u32,
    pub signed_prekey_pub: Vec<u8>,
    pub signed_prekey_sig: Vec<u8>,
    pub kyber_prekey_id: u32,
    pub kyber_prekey_pub: Vec<u8>,
    pub kyber_prekey_sig: Vec<u8>,
}

// Creates what is missing: identity, signed prekey, Kyber prekey. Never replaces an existing key.
pub fn init_keys(kv: &dyn KeyValueStore, ns: &str, now_ms: u64) -> SessionResult<()> {
    let mut store = LsStore::new(kv, ns);
    let mut rng = OsRng.unwrap_err();
    block_on(async {
        if !store.has_identity()? {
            let ik = IdentityKeyPair::generate(&mut rng);
            store.set(store.key("identity"), ik.serialize().to_vec(), "init_keys")?;
        }
        let ik = store.get_identity_key_pair().await?;
        let ts = Timestamp::from_epoch_millis(now_ms);
        if store.get_signed_pre_key(SIGNED_PREKEY_ID.into()).await.is_err() {
            let kp = KeyPair::generate(&mut rng);
            let sig = ik.private_key().calculate_signature(&kp.public_key.serialize(), &mut rng).map_err(SignalProtocolError::from)?;
            store
                .save_signed_pre_key(SIGNED_PREKEY_ID.into(), &SignedPreKeyRecord::new(SIGNED_PREKEY_ID.into(), ts, &kp, &sig))
                .await?;
        }
        if store.get_kyber_pre_key(KYBER_PREKEY_ID.into()).await.is_err() {
            let kp = kem::KeyPair::generate(kem::KeyType::Kyber1024, &mut rng);
            let sig = ik.private_key().calculate_signature(&kp.public_key.serialize(), &mut rng).map_err(SignalProtocolError::from)?;
            store
                .save_kyber_pre_key(KYBER_PREKEY_ID.into(), &KyberPreKeyRecord::new(KYBER_PREKEY_ID.into(), ts, &kp, &sig))
                .await?;
        }
        Ok(())
    })
}

pub fn bundle(kv: &dyn KeyValueStore, ns: &str) -> SessionResult<LsBundle> {
    let store = LsStore::new(kv, ns);
    block_on(async {
        let ik = store.get_identity_key_pair().await?;
        let spk = store.get_signed_pre_key(SIGNED_PREKEY_ID.into()).await?;
        let kpk = store.get_kyber_pre_key(KYBER_PREKEY_ID.into()).await?;
        Ok(LsBundle {
            identity_key: ik.identity_key().serialize().to_vec(),
            signed_prekey_id: SIGNED_PREKEY_ID,
            signed_prekey_pub: spk.public_key()?.serialize().to_vec(),
            signed_prekey_sig: spk.signature()?.to_vec(),
            kyber_prekey_id: KYBER_PREKEY_ID,
            kyber_prekey_pub: kpk.public_key()?.serialize().to_vec(),
            kyber_prekey_sig: kpk.signature()?.to_vec(),
        })
    })
}

pub fn identity_public(kv: &dyn KeyValueStore, ns: &str) -> SessionResult<Vec<u8>> {
    let store = LsStore::new(kv, ns);
    Ok(block_on(store.get_identity_key_pair())?.identity_key().serialize().to_vec())
}

fn to_prekey_bundle(b: &LsBundle) -> SessionResult<PreKeyBundle> {
    Ok(PreKeyBundle::new(
        REGISTRATION_ID,
        DeviceId::new(DEVICE).expect("device id 1 is valid"),
        None,
        b.signed_prekey_id.into(),
        PublicKey::deserialize(&b.signed_prekey_pub).map_err(SignalProtocolError::from)?,
        b.signed_prekey_sig.clone(),
        b.kyber_prekey_id.into(),
        kem::PublicKey::deserialize(&b.kyber_prekey_pub)?,
        b.kyber_prekey_sig.clone(),
        IdentityKey::decode(&b.identity_key)?,
    )?)
}

// Checks a bundle read from a relay (signatures over both prekeys by the identity key) without
// starting anything.
pub fn verify_bundle(b: &LsBundle) -> SessionResult<()> {
    let ik = IdentityKey::decode(&b.identity_key)?;
    let ok_spk = ik.public_key().verify_signature(&b.signed_prekey_pub, &b.signed_prekey_sig);
    let ok_kpk = ik.public_key().verify_signature(&b.kyber_prekey_pub, &b.kyber_prekey_sig);
    if ok_spk && ok_kpk { Ok(()) } else { Err(SessionError::Failed("bad bundle signature".into())) }
}

// ── 1-to-1 messages ────────────────────────────────────────────────────────────────────────────

pub struct LsCiphertext {
    // true: carries the session setup (sent until the peer answers on that session).
    pub prekey: bool,
    pub body: Vec<u8>,
}

pub fn has_session(kv: &dyn KeyValueStore, ns: &str, peer: &str) -> SessionResult<bool> {
    let store = LsStore::new(kv, ns);
    Ok(block_on(store.load_session(&address(peer)))?
        .map(|r| r.session_version().is_ok())
        .unwrap_or(false))
}

// Encrypts for `peer`. Without a usable session, sets one up from `bundle` first (or fails with
// NoSession when none is given). A setup nobody answered for 30 days counts as no session.
pub fn encrypt(
    kv: &dyn KeyValueStore,
    ns: &str,
    local: &str,
    peer: &str,
    bundle: Option<&LsBundle>,
    plaintext: &[u8],
    now_ms: u64,
) -> SessionResult<LsCiphertext> {
    let remote = address(peer);
    let local = address(local);
    let now = millis(now_ms);
    let mut sessions = LsStore::new(kv, ns);
    let mut identities = LsStore::new(kv, ns);
    let mut rng = OsRng.unwrap_err();
    block_on(async {
        let first = message_encrypt(plaintext, &remote, &local, &mut sessions, &mut identities, now, &mut rng).await;
        let msg = match first {
            Ok(m) => m,
            Err(SignalProtocolError::SessionNotFound(_)) => {
                let b = bundle.ok_or(SessionError::NoSession)?;
                process_prekey_bundle(&remote, &local, &mut sessions, &mut identities, &to_prekey_bundle(b)?, now, &mut rng).await?;
                message_encrypt(plaintext, &remote, &local, &mut sessions, &mut identities, now, &mut rng).await?
            }
            Err(e) => return Err(e.into()),
        };
        Ok(match msg {
            CiphertextMessage::PreKeySignalMessage(m) => LsCiphertext { prekey: true, body: m.serialized().to_vec() },
            CiphertextMessage::SignalMessage(m) => LsCiphertext { prekey: false, body: m.serialized().to_vec() },
            _ => return Err(SessionError::Internal("unexpected message type".into())),
        })
    })
}

pub fn decrypt(
    kv: &dyn KeyValueStore,
    ns: &str,
    local: &str,
    peer: &str,
    prekey: bool,
    body: &[u8],
) -> SessionResult<Vec<u8>> {
    let remote = address(peer);
    let local = address(local);
    let msg = if prekey {
        CiphertextMessage::PreKeySignalMessage(PreKeySignalMessage::try_from(body)?)
    } else {
        CiphertextMessage::SignalMessage(SignalMessage::try_from(body)?)
    };
    let mut sessions = LsStore::new(kv, ns);
    let mut identities = LsStore::new(kv, ns);
    let mut prekeys = LsStore::new(kv, ns);
    let signed = LsStore::new(kv, ns);
    let mut kyber = LsStore::new(kv, ns);
    let mut rng = OsRng.unwrap_err();
    Ok(block_on(message_decrypt(
        &msg, &remote, &local, &mut sessions, &mut identities, &mut prekeys, &signed, &mut kyber, &mut rng,
    ))?)
}

// Identifies the current session with `peer` (the initiator's base key), or None. Compared before
// and after decrypting a setup message, it tells a new session from a repeated setup header.
pub fn session_id(kv: &dyn KeyValueStore, ns: &str, peer: &str) -> SessionResult<Option<Vec<u8>>> {
    let store = LsStore::new(kv, ns);
    Ok(match block_on(store.load_session(&address(peer)))? {
        Some(r) => r.alice_base_key().ok().map(|k| k.to_vec()),
        None => None,
    })
}

// Drops the current session with `peer` (kept as archived state for late messages): the next
// encrypt sets up a new one from their bundle.
pub fn reset_session(kv: &dyn KeyValueStore, ns: &str, peer: &str) -> SessionResult<()> {
    let mut store = LsStore::new(kv, ns);
    let remote = address(peer);
    block_on(async {
        if let Some(mut rec) = store.load_session(&remote).await? {
            rec.archive_current_state()?;
            store.store_session(&remote, &rec).await?;
        }
        Ok(())
    })
}

// Everything about `peer` in this namespace: session and pinned identity.
pub fn forget_peer(kv: &dyn KeyValueStore, ns: &str, peer: &str) -> SessionResult<()> {
    let store = LsStore::new(kv, ns);
    let remote = address(peer);
    store.del(store.peer_key("session", &remote), "forget_peer")?;
    store.del(store.peer_key("peer", &remote), "forget_peer")?;
    Ok(())
}

// The peer's identity key as last seen (pinned on session setup), if any.
pub fn peer_identity(kv: &dyn KeyValueStore, ns: &str, peer: &str) -> SessionResult<Option<Vec<u8>>> {
    let store = LsStore::new(kv, ns);
    Ok(block_on(store.get_identity(&address(peer)))?.map(|k| k.serialize().to_vec()))
}

// Signal's safety number (60 digits) for this pair, the same on both phones.
pub fn safety_number(local_id: &str, local_key: &[u8], remote_id: &str, remote_key: &[u8]) -> SessionResult<String> {
    let fp = Fingerprint::new(
        2,
        5200,
        local_id.as_bytes(),
        &IdentityKey::decode(local_key)?,
        remote_id.as_bytes(),
        &IdentityKey::decode(remote_key)?,
    )
    .map_err(internal)?;
    fp.display_string().map_err(internal)
}

// ── Groups: sender keys ────────────────────────────────────────────────────────────────────────
//
// Each member has their own sender key per group, identified by a distribution id kept here per
// group. Rotating (a member left) switches to a new distribution id: the others need the new
// distribution message, sent to each of them over the 1-to-1 session as before.

fn group_dist_key(store: &LsStore, group_id: &str) -> String {
    store.key(&format!("gdist/{}", hex_hash(&[group_id.as_bytes()])))
}

fn current_distribution(store: &LsStore, group_id: &str) -> SessionResult<Option<Uuid>> {
    match store.get(group_dist_key(store, group_id), "current_distribution")? {
        Some(b) => Ok(Some(Uuid::from_slice(&b).map_err(internal)?)),
        None => Ok(None),
    }
}

// The distribution message for my current sender key in this group (created on first use).
pub fn group_distribution(kv: &dyn KeyValueStore, ns: &str, me: &str, group_id: &str) -> SessionResult<Vec<u8>> {
    let mut store = LsStore::new(kv, ns);
    let dist = match current_distribution(&store, group_id)? {
        Some(d) => d,
        None => {
            let d = Uuid::new_v4();
            store.set(group_dist_key(&store, group_id), d.as_bytes().to_vec(), "group_distribution")?;
            d
        }
    };
    let mut rng = OsRng.unwrap_err();
    let skdm = block_on(create_sender_key_distribution_message(&address(me), dist, &mut store, &mut rng))?;
    Ok(skdm.serialized().to_vec())
}

// New sender key for this group (a member left, or a reset): returns its distribution message.
pub fn group_rotate(kv: &dyn KeyValueStore, ns: &str, me: &str, group_id: &str) -> SessionResult<Vec<u8>> {
    let store = LsStore::new(kv, ns);
    store.del(group_dist_key(&store, group_id), "group_rotate")?;
    group_distribution(kv, ns, me, group_id)
}

// Distribution ids accepted from `sender` in `group_id` (most recent last). libsignal keys sender
// keys by (sender, distribution id) only; this list ties them to the group, so a message of one
// group can never be read as a message of another.
const KEPT_DISTRIBUTIONS: usize = 5;

fn peer_dists_key(store: &LsStore, group_id: &str, sender: &str) -> String {
    store.key(&format!("gpeer/{}", hex_hash(&[group_id.as_bytes(), sender.as_bytes()])))
}

fn peer_distributions(store: &LsStore, group_id: &str, sender: &str) -> SessionResult<Vec<Uuid>> {
    let raw = store.get(peer_dists_key(store, group_id, sender), "peer_distributions")?.unwrap_or_default();
    Ok(raw.chunks_exact(16).filter_map(|c| Uuid::from_slice(c).ok()).collect())
}

// Installs a member's sender key for this group, received over the 1-to-1 session.
pub fn group_process_distribution(kv: &dyn KeyValueStore, ns: &str, group_id: &str, sender: &str, skdm: &[u8]) -> SessionResult<()> {
    let mut store = LsStore::new(kv, ns);
    let msg = SenderKeyDistributionMessage::try_from(skdm)?;
    let dist = msg.distribution_id()?;
    block_on(process_sender_key_distribution_message(&address(sender), &msg, &mut store))?;
    let mut list = peer_distributions(&store, group_id, sender)?;
    list.retain(|d| *d != dist);
    list.push(dist);
    let start = list.len().saturating_sub(KEPT_DISTRIBUTIONS);
    let bytes: Vec<u8> = list[start..].iter().flat_map(|d| d.as_bytes().to_vec()).collect();
    store.set(peer_dists_key(&store, group_id, sender), bytes, "group_process_distribution")?;
    Ok(())
}

// Whether a sender key of `sender` for this group is installed here.
pub fn group_has_sender(kv: &dyn KeyValueStore, ns: &str, group_id: &str, sender: &str) -> SessionResult<bool> {
    let store = LsStore::new(kv, ns);
    Ok(!peer_distributions(&store, group_id, sender)?.is_empty())
}

pub fn group_encrypt(kv: &dyn KeyValueStore, ns: &str, me: &str, group_id: &str, plaintext: &[u8]) -> SessionResult<Vec<u8>> {
    let mut store = LsStore::new(kv, ns);
    let dist = current_distribution(&store, group_id)?.ok_or(SessionError::NoSenderKey)?;
    let mut rng = OsRng.unwrap_err();
    let m = block_on(ls_group_encrypt(&mut store, &address(me), dist, plaintext, &mut rng))?;
    Ok(m.serialized().to_vec())
}

pub fn group_decrypt(kv: &dyn KeyValueStore, ns: &str, group_id: &str, sender: &str, body: &[u8]) -> SessionResult<Vec<u8>> {
    let mut store = LsStore::new(kv, ns);
    let dist = SenderKeyMessage::try_from(body)?.distribution_id();
    if !peer_distributions(&store, group_id, sender)?.contains(&dist) {
        return Err(SessionError::NoSenderKey);
    }
    Ok(block_on(ls_group_decrypt(body, &mut store, &address(sender)))?)
}

fn sender_key_key(store: &LsStore, sender: &str, dist: Uuid) -> String {
    store.key(&format!("sk/{}/{}", hex_hash(&[sender.as_bytes()]), dist))
}

// Erases the sender keys of these members for this group (they left, or were removed): their
// messages can no longer be read here, even from a copy of the phone's storage.
pub fn group_forget_senders(kv: &dyn KeyValueStore, ns: &str, group_id: &str, senders: &[String]) -> SessionResult<()> {
    let store = LsStore::new(kv, ns);
    for sender in senders {
        for dist in peer_distributions(&store, group_id, sender)? {
            store.del(sender_key_key(&store, sender, dist), "group_forget_senders")?;
        }
        store.del(peer_dists_key(&store, group_id, sender), "group_forget_senders")?;
    }
    Ok(())
}

// Forgets everything this namespace holds for a group (I left it, was removed, or it was
// deleted): the members' sender keys, and my own current one.
pub fn group_forget(kv: &dyn KeyValueStore, ns: &str, me: &str, group_id: &str, members: &[String]) -> SessionResult<()> {
    group_forget_senders(kv, ns, group_id, members)?;
    let store = LsStore::new(kv, ns);
    if let Some(dist) = current_distribution(&store, group_id)? {
        store.del(sender_key_key(&store, me, dist), "group_forget")?;
    }
    store.del(group_dist_key(&store, group_id), "group_forget")?;
    Ok(())
}

#[cfg(test)]
mod tests;
