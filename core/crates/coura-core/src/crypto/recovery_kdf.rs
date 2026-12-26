// Identity key derived from the recovery code: Argon2id, the same parameters as every other secret
// COURA derives (64 MiB, 3 passes, 1 lane, see password_crypto), with a fixed salt so the same code
// gives the same identity on every device. The code itself is random (48 characters), so no
// derivation could be brute-forced; Argon2id keeps one rule for every secret, and makes guessing
// the missing characters of a partly seen code memory-hard. COURA had no users yet when it moved
// from PBKDF2, so codes made before are not read.

use crate::crypto::password_crypto::argon2id_key;
use crate::error::CouraResult;

// Fixed forever: changing one changes every identity.
pub const RECOVERY_KDF_SALT: &[u8] = b"COURA-NOSTR-KEY-V2";
pub const RECOVERY_KDF_OUTPUT_LEN: usize = 32;

// Cleans the user code before derivation: removes dashes, uppercases. Two devices with the same
// code must produce the same key whatever way it was typed.
fn clean_recovery_code(code: &str) -> String {
    code.replace('-', "").to_uppercase()
}

// Derives 32 bytes from a recovery code.
pub fn derive_from_recovery_code(code: &str) -> CouraResult<[u8; RECOVERY_KDF_OUTPUT_LEN]> {
    argon2id_key(&clean_recovery_code(code), RECOVERY_KDF_SALT)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clean_removes_dashes_and_uppercases() {
        assert_eq!(clean_recovery_code("abcd-EFGH"), "ABCDEFGH");
        assert_eq!(clean_recovery_code("ABCD-EFGH-1234"), "ABCDEFGH1234");
        assert_eq!(clean_recovery_code(""), "");
    }

    // Frozen output: any change to the derivation (parameters, salt, cleaning) fails here instead
    // of silently giving everyone a new identity.
    #[test]
    fn derivation_is_frozen() {
        let k = derive_from_recovery_code("ABCD-EFGH-JKLM-NPQR").unwrap();
        let hex: String = k.iter().map(|b| format!("{:02x}", b)).collect();
        assert_eq!(hex, "73b3a8e7a972038b4d1e59dd21cba6dc773bff0b1931dce738a1ef99f5d070e3");
    }
}
