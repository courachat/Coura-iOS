// Crypto module: encryption primitives and protocols of the core.
//
// Each submodule handles one protocol, isolated from the rest:
//   - nip44           : NIP-44 v2 (Nostr end-to-end encryption)
//   - nip59           : Gift Wrap
//   - recovery_kdf    : identity key from the recovery code (Argon2id)
//   - password_crypto : password-based encryption (key mode, .coura files)
//
// Isolation makes it possible to test each protocol on its own (official test vectors).

pub mod nip44;
pub mod nip59;
pub mod recovery_kdf;
pub mod password_crypto;
pub mod envelope;

// Public re-export: the name listed in coura.udl (`interface Nip44`).
pub use nip44::Nip44;
