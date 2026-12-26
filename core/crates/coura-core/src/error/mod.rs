// Typed core errors, exposed the same way to Kotlin and Swift.
//
// Rule: never panic in code callable from outside. Every failure returns a Result<_, CouraError>.
// With panic = "abort" (see the root Cargo.toml), a panic would be invisible to Kotlin/Swift and
// silently crash the app.
//
// The variants are deliberately generic (InvalidKey rather than InvalidSecp256k1PubkeyLength): they
// describe the kind of failure the caller can act on, not the technical detail. The detail goes to
// the logs through `log::warn!`, not into the error message.

use thiserror::Error;

#[derive(Debug, Error)]
pub enum CouraError {
    #[error("invalid key")]
    InvalidKey,

    #[error("invalid or corrupted ciphertext")]
    InvalidCiphertext,

    #[error("decryption failed")]
    DecryptionFailed,

    #[error("signature failed")]
    SignatureFailed,

    #[error("invalid format")]
    InvalidFormat,

    #[error("internal error: {0}")]
    Internal(String),
}

// Shorthand for Result<_, CouraError>.
pub type CouraResult<T> = Result<T, CouraError>;

// Conversions from the crypto library errors, flattened into our typed variants: the caller never
// needs to know the internal hierarchy of the libraries used.
//
// The original error detail is never put in the returned CouraError (only in the logs if needed),
// so an attacker triggering errors cannot learn about the internal state.

impl From<secp256k1::Error> for CouraError {
    fn from(e: secp256k1::Error) -> Self {
        log::debug!("secp256k1: {e:?}");
        CouraError::InvalidKey
    }
}

impl From<hex::FromHexError> for CouraError {
    fn from(e: hex::FromHexError) -> Self {
        log::debug!("hex: {e:?}");
        CouraError::InvalidFormat
    }
}

impl From<base64::DecodeError> for CouraError {
    fn from(e: base64::DecodeError) -> Self {
        log::debug!("base64: {e:?}");
        CouraError::InvalidFormat
    }
}
