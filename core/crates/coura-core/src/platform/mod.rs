// OS abstraction traits: the contract between the portable core and each host platform (Android,
// iOS, WASM, Desktop).
//
// The core never talks to the OS directly. It calls a trait, and each platform provides its
// implementation through UniFFI (Kotlin/Swift) or wasm-bindgen (Web).
//
// These traits are deliberately thin: only what the core needs, never "just in case", since every
// method here must be implemented on every target platform.

use zeroize::Zeroize;

// Clock
// The core needs timestamps for:
//   - the `created_at` field of Nostr events (Unix seconds)
//   - TTL message expiry
//   - the Signal session nonce
//
// A trait rather than `std::time::SystemTime` directly, to:
//   - test (inject a fixed clock)
//   - support WASM (SystemTime exists but returns 0 in some contexts)
//   - keep the core testable without depending on the system
pub trait Clock: Send + Sync {
    // Unix timestamp in seconds, as Nostr events expect.
    fn now_secs(&self) -> u64;

    // In milliseconds, for internal timings (dedup, retry).
    fn now_millis(&self) -> u64;
}

// Cryptographic randomness
// A single entropy source used throughout the core. It allows:
//   - injecting a deterministic RNG in tests (NIP-44 vectors)
//   - delegating to SecureRandom on Android, SecRandomCopyBytes on iOS, crypto.getRandomValues on
//     the Web: each platform uses its own API.
pub trait Random: Send + Sync {
    // Fills `dest` with cryptographically secure random bytes. Panicking is not an option (see
    // error/mod.rs): each implementation must have an entropy source available or return Err. A
    // panic in the RNG would silently crash the whole app under panic = "abort".
    fn fill_bytes(&self, dest: &mut [u8]) -> Result<(), RandomError>;
}

#[derive(Debug, thiserror::Error)]
pub enum RandomError {
    #[error("entropy source unavailable")]
    Unavailable,
}

// Portable logger
// The `log` crate (standard facade) is used rather than a trait here: it is the Rust convention,
// each platform sets up its own backend (android_logger, os_log through the oslog crate,
// console_log). The core writes `log::warn!(...)` without knowing where it goes.

// Self-erasing key buffer
// Wrapper for any 32-byte secret (private key, session key, file encryption key). Drop calls
// zeroize() automatically, so it cannot be forgotten, unlike manual privKey.fill(0) calls in
// Kotlin, which are fragile (the GC may have copied the bytes elsewhere before the fill runs).
#[derive(Zeroize)]
#[zeroize(drop)]
pub struct SecretKey32(pub [u8; 32]);

impl SecretKey32 {
    pub fn zero() -> Self {
        Self([0u8; 32])
    }

    pub fn from_slice(s: &[u8]) -> Option<Self> {
        if s.len() != 32 {
            return None;
        }
        let mut buf = [0u8; 32];
        buf.copy_from_slice(s);
        Some(Self(buf))
    }

    pub fn as_bytes(&self) -> &[u8; 32] {
        &self.0
    }
}
