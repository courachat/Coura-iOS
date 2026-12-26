// Official NIP-44 v2 vectors (paulmillr/nip44 repository).
//
// These tests guarantee compatibility with the rest of the Nostr ecosystem: a message encrypted by
// the Rust core can be decrypted by any other compliant client, and vice versa.
//
// tests/vectors/nip44.vectors.json mirrors:
// https://github.com/paulmillr/nip44/blob/main/nip44.vectors.json
//
// Update it if the spec changes (no change since March 2024).

use serde_json::Value;
use sha2::{Digest, Sha256};

use coura_core::crypto::nip44::test_api;

// Loads the JSON only once instead of parsing it again for every test.
fn vectors() -> &'static Value {
    use std::sync::OnceLock;
    static V: OnceLock<Value> = OnceLock::new();
    V.get_or_init(|| {
        let raw = include_str!("vectors/nip44.vectors.json");
        serde_json::from_str(raw).expect("valid NIP-44 v2 JSON vectors")
    })
}

fn valid() -> &'static Value {
    &vectors()["v2"]["valid"]
}

fn invalid() -> &'static Value {
    &vectors()["v2"]["invalid"]
}

// VALID / get_conversation_key (35 vectors)
// Each entry gives (sec1, pub2) and the expected 32-byte result.
#[test]
fn official_get_conversation_key() {
    let arr = valid()["get_conversation_key"].as_array().unwrap();
    assert!(arr.len() >= 30, "at least 30 vectors expected");

    let mut failures = 0usize;
    for (i, v) in arr.iter().enumerate() {
        let sec1 = v["sec1"].as_str().unwrap();
        let pub2 = v["pub2"].as_str().unwrap();
        let expected_hex = v["conversation_key"].as_str().unwrap();

        let got = test_api::conversation_key_bytes(sec1, pub2)
            .unwrap_or_else(|e| panic!("vec {i}: conversation_key error: {e:?}"));
        let expected = hex::decode(expected_hex).unwrap();
        if got.as_slice() != expected.as_slice() {
            failures += 1;
            eprintln!(
                "vec {i} FAIL:\n  sec1={sec1}\n  pub2={pub2}\n  expected={expected_hex}\n  got     ={}",
                hex::encode(got)
            );
        }
    }
    assert_eq!(failures, 0, "{failures} conversation_key vector(s) failed");
}

// VALID / get_message_keys
// A single block: a fixed conversation_key, several (nonce → chacha_key + chacha_nonce + hmac_key).
// Checks HKDF-Expand.
#[test]
fn official_get_message_keys() {
    let block = &valid()["get_message_keys"];
    let ck = block["conversation_key"].as_str().unwrap();
    let entries = block["keys"].as_array().unwrap();
    assert!(!entries.is_empty(), "message_keys vectors present");

    let mut failures = 0usize;
    for (i, entry) in entries.iter().enumerate() {
        let nonce = entry["nonce"].as_str().unwrap();
        let expected_chacha_key = hex::decode(entry["chacha_key"].as_str().unwrap()).unwrap();
        let expected_chacha_nonce = hex::decode(entry["chacha_nonce"].as_str().unwrap()).unwrap();
        let expected_hmac_key = hex::decode(entry["hmac_key"].as_str().unwrap()).unwrap();

        let (cc_key, cc_nonce, hmac_key) = test_api::message_keys(ck, nonce)
            .unwrap_or_else(|e| panic!("vec {i}: message_keys error: {e:?}"));

        let mut ok = true;
        if cc_key.as_slice() != expected_chacha_key.as_slice() {
            eprintln!(
                "vec {i} chacha_key:\n  expected={}\n  got     ={}",
                hex::encode(&expected_chacha_key),
                hex::encode(cc_key)
            );
            ok = false;
        }
        if cc_nonce.as_slice() != expected_chacha_nonce.as_slice() {
            eprintln!(
                "vec {i} chacha_nonce:\n  expected={}\n  got     ={}",
                hex::encode(&expected_chacha_nonce),
                hex::encode(cc_nonce)
            );
            ok = false;
        }
        if hmac_key.as_slice() != expected_hmac_key.as_slice() {
            eprintln!(
                "vec {i} hmac_key:\n  expected={}\n  got     ={}",
                hex::encode(&expected_hmac_key),
                hex::encode(hmac_key)
            );
            ok = false;
        }
        if !ok {
            failures += 1;
        }
    }
    assert_eq!(failures, 0, "{failures} message_keys vector(s) failed");
}

// VALID / calc_padded_len (24 vectors)
// List of [input_length, expected_padded_length] pairs.
#[test]
fn official_calc_padded_len() {
    let arr = valid()["calc_padded_len"].as_array().unwrap();
    for (i, pair) in arr.iter().enumerate() {
        let list = pair.as_array().unwrap();
        let input = list[0].as_u64().unwrap() as usize;
        let expected = list[1].as_u64().unwrap() as usize;
        let got = test_api::padded_len(input);
        assert_eq!(
            got, expected,
            "vec {i}: calc_padded_len({input}) = {got}, expected {expected}"
        );
    }
}

// VALID / encrypt_decrypt (10 vectors)
// Full encryption with a fixed nonce: must produce exactly the expected payload, bit for bit, and
// decrypting it gives back the plaintext.
#[test]
fn official_encrypt_decrypt() {
    let arr = valid()["encrypt_decrypt"].as_array().unwrap();
    assert!(!arr.is_empty());

    for (i, v) in arr.iter().enumerate() {
        let ck = v["conversation_key"].as_str().unwrap();
        let nonce = v["nonce"].as_str().unwrap();
        let plaintext = v["plaintext"].as_str().unwrap();
        let expected_payload = v["payload"].as_str().unwrap();

        // Deterministic encrypt: output identical to the expected one.
        let got_payload = test_api::encrypt_deterministic(plaintext, ck, nonce)
            .unwrap_or_else(|e| panic!("vec {i}: encrypt error: {e:?}"));
        assert_eq!(
            got_payload, expected_payload,
            "vec {i} encrypt mismatch"
        );

        // Decrypt: the plaintext comes back.
        let got_plain = test_api::decrypt_with_conv_key(expected_payload, ck)
            .unwrap_or_else(|e| panic!("vec {i}: decrypt error: {e:?}"));
        assert_eq!(got_plain, plaintext, "vec {i} decrypt mismatch");
    }
}

// VALID / encrypt_decrypt_long_msg (3 vectors)
// Long message vectors: the plaintext is a short `pattern` repeated `repeat` times. Checks that the
// SHA256 of the generated plaintext matches `plaintext_sha256`, then encrypts and compares the
// payload SHA256 with `payload_sha256`. The file does not store the raw megabytes, to stay light.
#[test]
fn official_encrypt_decrypt_long_msg() {
    let arr = valid()["encrypt_decrypt_long_msg"].as_array().unwrap();
    assert!(!arr.is_empty());

    for (i, v) in arr.iter().enumerate() {
        let ck = v["conversation_key"].as_str().unwrap();
        let nonce = v["nonce"].as_str().unwrap();
        let pattern = v["pattern"].as_str().unwrap();
        let repeat = v["repeat"].as_u64().unwrap() as usize;
        let expected_plain_hash = v["plaintext_sha256"].as_str().unwrap();
        let expected_payload_hash = v["payload_sha256"].as_str().unwrap();

        let plaintext = pattern.repeat(repeat);
        let actual_plain_hash = hex::encode(Sha256::digest(plaintext.as_bytes()));
        assert_eq!(
            actual_plain_hash, expected_plain_hash,
            "vec {i}: plaintext_sha256 mismatch"
        );

        let payload = test_api::encrypt_deterministic(&plaintext, ck, nonce)
            .unwrap_or_else(|e| panic!("vec {i}: long encrypt error: {e:?}"));
        let actual_payload_hash = hex::encode(Sha256::digest(payload.as_bytes()));
        assert_eq!(
            actual_payload_hash, expected_payload_hash,
            "vec {i}: payload_sha256 mismatch"
        );

        // Round trip to confirm symmetry on long content.
        let recovered = test_api::decrypt_with_conv_key(&payload, ck)
            .unwrap_or_else(|e| panic!("vec {i}: long decrypt error: {e:?}"));
        assert_eq!(recovered.len(), plaintext.len(), "vec {i}: length");
        assert_eq!(recovered, plaintext, "vec {i}: content");
    }
}

// INVALID / encrypt_msg_lengths
// List of integers: plaintext lengths that must be rejected at encryption (typically 0 and >
// 65535).
#[test]
fn official_invalid_encrypt_msg_lengths() {
    let arr = invalid()["encrypt_msg_lengths"].as_array().unwrap();
    // Arbitrary but valid conversation_key and nonce: the failure must come from the length only.
    let ck = "3dfef0ce2a4d80a25e7a328accf73448ef67096f65f79588e358d9a0eb9013f1";
    let nonce = "0000000000000000000000000000000000000000000000000000000000000001";

    for (i, v) in arr.iter().enumerate() {
        let len = v.as_u64().unwrap() as usize;
        // Builds a plaintext of the required length (any content). For len=0: empty string. For
        // very long ones, cap to avoid OOM (66000 is reasonable for this test).
        let plaintext = if len == 0 {
            String::new()
        } else if len > 100_000 {
            // Length beyond the allowed range: the vector tests the upper bound, no need to
            // allocate that much.
            "x".repeat(65536)
        } else {
            "x".repeat(len)
        };
        let res = test_api::encrypt_deterministic(&plaintext, ck, nonce);
        assert!(
            res.is_err(),
            "vec {i}: length {len} should have been rejected"
        );
    }
}

// INVALID / get_conversation_key (8 vectors)
// Malformed secret or public keys must return an error rather than a silently wrong deterministic
// result.
#[test]
fn official_invalid_get_conversation_key() {
    let arr = invalid()["get_conversation_key"].as_array().unwrap();
    let mut failures = 0usize;
    for (i, v) in arr.iter().enumerate() {
        let sec1 = v["sec1"].as_str().unwrap();
        let pub2 = v["pub2"].as_str().unwrap();
        let note = v["note"].as_str().unwrap_or("");

        let res = test_api::conversation_key_bytes(sec1, pub2);
        if res.is_ok() {
            failures += 1;
            eprintln!(
                "vec {i} ({note}) should have failed, but succeeded:\n  sec1={sec1}\n  pub2={pub2}"
            );
        }
    }
    assert_eq!(failures, 0, "{failures} invalid_get_conversation_key vector(s) wrongly accepted");
}

// INVALID / decrypt (12 vectors)
// Malformed payloads, invalid MAC, wrong version, broken padding…
#[test]
fn official_invalid_decrypt() {
    let arr = invalid()["decrypt"].as_array().unwrap();
    let mut failures = 0usize;
    for (i, v) in arr.iter().enumerate() {
        let ck = v["conversation_key"].as_str().unwrap();
        let payload = v["payload"].as_str().unwrap();
        let note = v["note"].as_str().unwrap_or("");

        let res = test_api::decrypt_with_conv_key(payload, ck);
        if res.is_ok() {
            failures += 1;
            eprintln!("vec {i} ({note}) should have failed to decrypt, but succeeded");
        }
    }
    assert_eq!(failures, 0, "{failures} invalid_decrypt vector(s) wrongly accepted");
}
