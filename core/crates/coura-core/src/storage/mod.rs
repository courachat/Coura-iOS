// Storage: platform abstraction for key-value persistence.
//
// The Rust core never talks directly to SQLCipher, Core Data, IndexedDB or any other storage
// backend. Instead it defines the `KeyValueStore` trait, which each platform implements its own
// way:
//
//   Android → wrapper around the SQLCipher DAO (kvGet/kvSet)
//   iOS     → wrapper around Core Data or the Keychain
//   Web     → wrapper around IndexedDB
//   Desktop → wrapper around sled/rocksdb/rusqlite as needed
//
// The platform creates its implementation at startup, injects it into the core (through a UniFFI
// `callback interface` binding), and the core uses it to persist all its durable data.
//
// Conventions
//
// Keys: arbitrary UTF-8 strings, hierarchical with '/' separators to allow listing by prefix (see
// the constants below). A key is at most 256 bytes; the implementer may refuse longer ones. Never
// put secrets in keys (they can show up in logs or plaintext backups).
//
// Values: arbitrary bytes. The core encodes what it needs as JSON, bincode or a compact binary
// format depending on the module. The platform never looks at the content: it only
// stores/retrieves/lists.
//
// Atomicity: individual operations are atomic (get, set, delete). No multi-operation transactions;
// a `transaction(closure)` method with a UniFFI-friendly pattern can be added if a module needs
// one.
//
// Errors: the trait returns `Result<_, StorageError>`. The core converts to `CouraError::Internal`
// before propagating to the final caller. The implementer may return `StorageError::Unavailable`
// when the backend cannot be reached (database closed, disk full, permissions).

use std::collections::HashMap;
use std::sync::Mutex;
use thiserror::Error;

// Storage errors
// Kept apart from CouraError because they are infrastructure issues (disk, database, permissions),
// not crypto or protocol issues. The core converts them to CouraError::Internal when propagating to
// the final caller, which does not see the distinction.
#[derive(Debug, Error)]
pub enum StorageError {
    #[error("storage backend unavailable")]
    Unavailable,

    #[error("key too long (max 256 bytes)")]
    KeyTooLong,

    #[error("value too large")]
    ValueTooLarge,

    // Catch-all for any other backend failure. The detailed message goes to the logs on the
    // platform implementation side (the caller cannot react specifically to it anyway: it only
    // means "something is wrong with storage, retry later").
    #[error("other storage error")]
    Other,
}

pub type StorageResult<T> = Result<T, StorageError>;

// The main trait
// Three rules for the implementer:
//
//   1. `get(missing_key)` returns `Ok(None)`, never Err. Errors are reserved for actual
//      infrastructure problems.
//
//   2. `set` replaces the existing value on collision. No "insert only if absent": the core does
//      that with get+set when useful.
//
//   3. `list_keys(prefix)` returns ONLY the keys starting with this prefix, without values (like
//      "LIKE 'p%'" in SQL). The order is not guaranteed; the caller sorts if needed. Implementers
//      should not return millions of keys at once: cap at a few thousand, or document the limit.
//
// Send + Sync + 'static: required to be stored in an Arc and passed across the UniFFI callback
// interface FFI boundary.
pub trait KeyValueStore: Send + Sync + 'static {
    fn get(&self, key: String) -> StorageResult<Option<Vec<u8>>>;
    fn set(&self, key: String, value: Vec<u8>) -> StorageResult<()>;
    fn delete(&self, key: String) -> StorageResult<()>;
    fn list_keys(&self, prefix: String) -> StorageResult<Vec<String>>;
}

// Key namespaces
// The constants below document the naming convention of each core module, so a future addition
// never silently collides with an existing key.
//
// Rule: each module reserves a prefix and documents its subkeys here. A module never READS or
// WRITES another module's prefix.

// User identity (KV, one record per account).
pub const KEY_IDENTITY_PRIVKEY: &str = "identity/privkey";
pub const KEY_IDENTITY_PUBKEY_HEX: &str = "identity/pubkey_hex";
pub const KEY_IDENTITY_COURA_ID: &str = "identity/coura_id";
pub const KEY_IDENTITY_RECOVERY_CODE: &str = "identity/recovery_code";

// UI preferences. Format: "pref/<slug>", free on the app side.
pub const PREFIX_PREFERENCES: &str = "pref/";

// Alias directory cache (BASE32 alias → hex pubkey). Mirrors `nostr_dir_<alias>` on the Kotlin
// side.
pub const PREFIX_ALIAS_CACHE: &str = "dir/";

// Signed relay bootstrap: last received, validated.
pub const KEY_BOOTSTRAP_RELAYS: &str = "bootstrap/relays";

// Contacts' NIP-65 cache (preferred relays). Key: "relay/nip65/<pubkey_hex>".
pub const PREFIX_RELAY_NIP65_CACHE: &str = "relay/nip65/";

// Contacts' NIP-17 cache (DM relays). Key: "relay/nip17/<pubkey_hex>".
pub const PREFIX_RELAY_NIP17_CACHE: &str = "relay/nip17/";

// Signal sessions: serialized Double Ratchet, one entry per peer. Key:
// "signal/session/<peer_pubkey_hex>".
pub const PREFIX_SIGNAL_SESSION: &str = "signal/session/";

// Signal prekeys (single use). Key: "signal/prekey/<id_u32>".
pub const PREFIX_SIGNAL_PREKEY: &str = "signal/prekey/";

// Signal signed prekey (periodic rotation). Key: "signal/spk/<id_u32>".
pub const PREFIX_SIGNAL_SIGNED_PREKEY: &str = "signal/spk/";

// Contacts' Signal identity (TOFU). Key: "signal/identity/<peer_pubkey_hex>".
pub const PREFIX_SIGNAL_IDENTITY: &str = "signal/identity/";

// Group sessions: my own sender key for a group I send in. Key: "groups/session/self/<group_id>".
pub const PREFIX_GROUP_SENDER_SELF: &str = "groups/session/self/";

// Group sessions: a peer's sender key in a group (for receiving). Key:
// "groups/session/peer/<group_id>/<sender_pubkey_hex>". Skipped keys are EMBEDDED in the serialized
// PeerSenderKey: no separate prefix, pruning is done with prune_expired() then a re-save.
pub const PREFIX_GROUP_SENDER_PEER: &str = "groups/session/peer/";

// Reference implementation: in-memory storage (tests only)
// Serves as:
//   1. Backend for the core unit tests (Signal, groups, messages) without depending on an actual
//      backend
//   2. A concise example implementation the platform can look at to understand the expected
//      contract
//
// Never used in production: data is lost on every process restart.
pub struct MemoryStorage {
    inner: Mutex<HashMap<String, Vec<u8>>>,
}

impl MemoryStorage {
    pub fn new() -> Self {
        Self {
            inner: Mutex::new(HashMap::new()),
        }
    }

    // Number of entries, useful for test assertions. Not in the public trait because no core code
    // needs it (modules know what they store).
    #[cfg(test)]
    pub fn len(&self) -> usize {
        self.inner.lock().unwrap().len()
    }
}

impl Default for MemoryStorage {
    fn default() -> Self {
        Self::new()
    }
}

impl KeyValueStore for MemoryStorage {
    fn get(&self, key: String) -> StorageResult<Option<Vec<u8>>> {
        // Copies the value, since the trait returns an owned Vec<u8>. Acceptable cost: typical
        // values (Signal sessions, JSON events) are a few kilobytes, not megabytes.
        Ok(self.inner.lock().unwrap().get(&key).cloned())
    }

    fn set(&self, key: String, value: Vec<u8>) -> StorageResult<()> {
        if key.len() > 256 {
            return Err(StorageError::KeyTooLong);
        }
        self.inner.lock().unwrap().insert(key, value);
        Ok(())
    }

    fn delete(&self, key: String) -> StorageResult<()> {
        self.inner.lock().unwrap().remove(&key);
        // Deleting a missing key is not an error: the operation is idempotent (useful to "make sure
        // it is gone" without checking first).
        Ok(())
    }

    fn list_keys(&self, prefix: String) -> StorageResult<Vec<String>> {
        let map = self.inner.lock().unwrap();
        Ok(map
            .keys()
            .filter(|k| k.starts_with(&prefix))
            .cloned()
            .collect())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn get_absent_returns_none_not_err() {
        let s = MemoryStorage::new();
        let v = s.get("inexistante".to_string()).unwrap();
        assert!(v.is_none(), "a missing key must return Ok(None)");
    }

    #[test]
    fn set_get_roundtrip() {
        let s = MemoryStorage::new();
        s.set("k".into(), vec![1, 2, 3]).unwrap();
        let v = s.get("k".into()).unwrap();
        assert_eq!(v, Some(vec![1, 2, 3]));
    }

    #[test]
    fn set_replaces_existing() {
        let s = MemoryStorage::new();
        s.set("k".into(), vec![1]).unwrap();
        s.set("k".into(), vec![2, 3]).unwrap();
        assert_eq!(s.get("k".into()).unwrap(), Some(vec![2, 3]));
    }

    #[test]
    fn delete_removes() {
        let s = MemoryStorage::new();
        s.set("k".into(), vec![1]).unwrap();
        s.delete("k".into()).unwrap();
        assert!(s.get("k".into()).unwrap().is_none());
    }

    #[test]
    fn delete_absent_is_ok() {
        // Idempotent operation: deleting a missing key must not return an error. Keeps calling code
        // simpler: just delete, no "if exists then delete".
        let s = MemoryStorage::new();
        assert!(s.delete("never_created".into()).is_ok());
    }

    #[test]
    fn list_keys_by_prefix() {
        let s = MemoryStorage::new();
        s.set("signal/session/alice".into(), vec![1]).unwrap();
        s.set("signal/session/bob".into(), vec![2]).unwrap();
        s.set("signal/prekey/1".into(), vec![3]).unwrap();
        s.set("identity/privkey".into(), vec![4]).unwrap();

        let mut sessions = s.list_keys("signal/session/".into()).unwrap();
        sessions.sort(); // list_keys does not guarantee the order
        assert_eq!(sessions, vec!["signal/session/alice", "signal/session/bob"]);

        let mut all_signal = s.list_keys("signal/".into()).unwrap();
        all_signal.sort();
        assert_eq!(
            all_signal,
            vec![
                "signal/prekey/1",
                "signal/session/alice",
                "signal/session/bob"
            ]
        );

        // Empty prefix = every key.
        assert_eq!(s.list_keys("".into()).unwrap().len(), 4);

        // Prefix matching nothing.
        assert!(s.list_keys("groups/".into()).unwrap().is_empty());
    }

    #[test]
    fn key_too_long_rejected() {
        let s = MemoryStorage::new();
        let too_long = "x".repeat(257);
        assert!(matches!(
            s.set(too_long, vec![1]),
            Err(StorageError::KeyTooLong)
        ));
        // Exactly 256 passes.
        assert!(s.set("x".repeat(256), vec![1]).is_ok());
    }

    #[test]
    fn empty_value_supported() {
        // An empty value is legitimate, e.g. a "flag present" entry where only the key's existence
        // matters.
        let s = MemoryStorage::new();
        s.set("flag".into(), vec![]).unwrap();
        assert_eq!(s.get("flag".into()).unwrap(), Some(vec![]));
    }

    #[test]
    fn large_value_supported() {
        // 1 MB: a realistic case (full Signal session after a long conversation, encrypted
        // bootstrap event). No artificial limit by default; the platform implementer may set one.
        let s = MemoryStorage::new();
        let big = vec![0xABu8; 1_000_000];
        s.set("big".into(), big.clone()).unwrap();
        assert_eq!(s.get("big".into()).unwrap(), Some(big));
    }

    #[test]
    fn concurrent_access_via_mutex() {
        use std::sync::Arc;
        use std::thread;
        // Shows that MemoryStorage is Send+Sync, safe to use from several core threads. An actual
        // SQLCipher backend must be concurrency-safe too.
        let s = Arc::new(MemoryStorage::new());
        let handles: Vec<_> = (0..10)
            .map(|i| {
                let s = s.clone();
                thread::spawn(move || {
                    s.set(format!("k{i}"), vec![i as u8]).unwrap();
                })
            })
            .collect();
        for h in handles {
            h.join().unwrap();
        }
        assert_eq!(s.len(), 10);
    }

    #[test]
    fn namespace_constants_dont_overlap() {
        // Sanity check: the documented prefixes do not overlap (no module prefix is a prefix of
        // another, otherwise list_keys on a short prefix would return keys from another module).
        let prefixes = [
            "identity/",
            PREFIX_PREFERENCES,
            PREFIX_ALIAS_CACHE,
            "bootstrap/",
            "relay/",
            "signal/",
            "groups/",
        ];
        for (i, a) in prefixes.iter().enumerate() {
            for (j, b) in prefixes.iter().enumerate() {
                if i == j {
                    continue;
                }
                assert!(
                    !a.starts_with(b) && !b.starts_with(a),
                    "overlapping prefixes: '{a}' and '{b}'"
                );
            }
        }
    }
}
