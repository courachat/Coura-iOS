// NIP-01 Nostr events: construction, canonical serialization, ID, signature.
//
// Spec: https://github.com/nostr-protocol/nips/blob/master/01.md
//
// A Nostr event is a JSON object with 7 fields:
//   id, pubkey, created_at, kind, tags, content, sig
//
// The `id` is computed as follows:
//   1. Build the array [0, pubkey, created_at, kind, tags, content]
//   2. Serialize it as compact UTF-8 JSON following strict rules
//   3. SHA-256 of the resulting string → 32 bytes → lowercase hex
//
// The `sig` is then a BIP-340 Schnorr signature over the id (32 bytes), not over the full string.
// It is 64 bytes, lowercase hex in the `sig` field.
//
// Serialization caveat
// NIP-01 has STRICTER rules than standard JSON:
//   - Only 7 characters must be escaped in `content` (0x08, 0x09, 0x0A, 0x0C, 0x0D, 0x22, 0x5C)
//   - Every other character, including unlisted control characters < 0x20 (such as 0x01), must
//     appear VERBATIM
//   - serde_json escapes those control characters as \u00XX by default → it produces a DIFFERENT ID
//     from a compliant client
//
// Hence a dedicated serializer for the canonical ID string. It is also used for the final JSON sent
// to relays, so there are never two competing formats.

use crate::error::{CouraError, CouraResult};
use crate::nostr::keys::{sign_schnorr, verify_schnorr};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

// Event representation
// Same serde structure as Nostr relays expect: just the 7 fields. Field order in the final JSON
// does not matter to the protocol (JSON objects are unordered), but the canonical order is kept for
// readability.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Event {
    pub id: String,
    pub pubkey: String,
    pub created_at: u64,
    pub kind: u32,
    pub tags: Vec<Vec<String>>,
    pub content: String,
    pub sig: String,
}

// Event not signed yet
// Intermediate type: everything except `id` and `sig`. Used to build an event cleanly before
// hashing and signing it. An Event without id/sig cannot exist, so an Event is always well formed.
#[derive(Debug, Clone)]
pub struct UnsignedEvent {
    pub pubkey: String,
    pub created_at: u64,
    pub kind: u32,
    pub tags: Vec<Vec<String>>,
    pub content: String,
}

impl UnsignedEvent {
    // Convenience constructor: the pubkey comes from the caller's key pair, the timestamp from a
    // `Clock` (platform trait), the tags and kind from the use case. `created_at` in Unix seconds,
    // as NIP-01 requires.
    pub fn new(
        pubkey_hex: String,
        created_at: u64,
        kind: u32,
        tags: Vec<Vec<String>>,
        content: String,
    ) -> Self {
        Self {
            pubkey: pubkey_hex,
            created_at,
            kind,
            tags,
            content,
        }
    }

    // Computes the canonical NIP-01 ID (SHA-256 of the serialized string). Returns 32 raw bytes,
    // used for the signature and for hex display.
    pub fn compute_id(&self) -> [u8; 32] {
        let canonical = serialize_for_id(
            &self.pubkey,
            self.created_at,
            self.kind,
            &self.tags,
            &self.content,
        );
        let hash = Sha256::digest(canonical.as_bytes());
        let mut out = [0u8; 32];
        out.copy_from_slice(&hash);
        out
    }

    // Signs the event with `privkey` (32 bytes). Returns a complete Event, ready to serialize and
    // send to a relay.
    pub fn sign(self, privkey: &[u8]) -> CouraResult<Event> {
        let id_bytes = self.compute_id();
        let sig_bytes = sign_schnorr(&id_bytes, privkey)?;
        Ok(Event {
            id: hex::encode(id_bytes),
            pubkey: self.pubkey,
            created_at: self.created_at,
            kind: self.kind,
            tags: self.tags,
            content: self.content,
            sig: hex::encode(sig_bytes),
        })
    }
}

impl Event {
    // Checks the Schnorr signature of a received event: mandatory for EVERY event coming from a
    // relay, before using it. An event whose signature does not verify must be silently ignored
    // (malicious relay, corruption, MITM).
    //
    // Returns:
    //   Ok(true)  : valid signature AND recomputed id matches
    //   Ok(false) : invalid signature OR mismatching id
    //   Err       : malformed fields (invalid hex, lengths)
    pub fn verify(&self) -> CouraResult<bool> {
        // 1. Recompute the id from the fields: protects against events whose id does not match the
        //    content (an attacker who changed the array after signing). A mismatching id
        //    invalidates the event, even if the signature is cryptographically valid over the wrong
        //    hash.
        let computed_id = {
            let canonical = serialize_for_id(
                &self.pubkey,
                self.created_at,
                self.kind,
                &self.tags,
                &self.content,
            );
            let h = Sha256::digest(canonical.as_bytes());
            let mut out = [0u8; 32];
            out.copy_from_slice(&h);
            out
        };
        let declared_id = hex::decode(&self.id).map_err(|_| CouraError::InvalidFormat)?;
        if declared_id.len() != 32 {
            return Err(CouraError::InvalidFormat);
        }
        // Constant-time comparison (little impact here, but good hygiene).
        use subtle::ConstantTimeEq;
        if computed_id.ct_eq(&declared_id).unwrap_u8() == 0 {
            return Ok(false);
        }

        // 2. Check the Schnorr signature over the recomputed id.
        let sig_bytes = hex::decode(&self.sig).map_err(|_| CouraError::InvalidFormat)?;
        if sig_bytes.len() != 64 {
            return Err(CouraError::InvalidFormat);
        }
        let pubkey_bytes = hex::decode(&self.pubkey).map_err(|_| CouraError::InvalidFormat)?;
        if pubkey_bytes.len() != 32 {
            return Err(CouraError::InvalidFormat);
        }
        let mut sig_arr = [0u8; 64];
        sig_arr.copy_from_slice(&sig_bytes);
        let mut pk_arr = [0u8; 32];
        pk_arr.copy_from_slice(&pubkey_bytes);

        Ok(verify_schnorr(&computed_id, &sig_arr, &pk_arr))
    }

    // Serializes the event for sending to a relay. The JSON is built by hand so `content` (user
    // text) gets the same strict escaping rules as the ID string, so the same event never has two
    // different forms.
    pub fn to_json(&self) -> String {
        // Built by hand to control the escaping of content. Fields in alphabetical order, the
        // convention of most Nostr clients (nostr-tools, etc.).
        let mut out = String::new();
        out.push('{');
        push_key(&mut out, "content");
        push_string_value_nip01(&mut out, &self.content);
        out.push(',');
        push_key(&mut out, "created_at");
        out.push_str(&self.created_at.to_string());
        out.push(',');
        push_key(&mut out, "id");
        push_string_value_nip01(&mut out, &self.id);
        out.push(',');
        push_key(&mut out, "kind");
        out.push_str(&self.kind.to_string());
        out.push(',');
        push_key(&mut out, "pubkey");
        push_string_value_nip01(&mut out, &self.pubkey);
        out.push(',');
        push_key(&mut out, "sig");
        push_string_value_nip01(&mut out, &self.sig);
        out.push(',');
        push_key(&mut out, "tags");
        push_tags(&mut out, &self.tags);
        out.push('}');
        out
    }
}

// Canonical serialization for the ID (NIP-01 spec)
// Produces exactly: [0,"<pubkey>",<ts>,<kind>,[[...tags]],"<content>"] with the spec's strict
// escaping rules.
pub(crate) fn serialize_for_id(
    pubkey_hex: &str,
    created_at: u64,
    kind: u32,
    tags: &[Vec<String>],
    content: &str,
) -> String {
    let mut out = String::with_capacity(128 + content.len());
    out.push('[');
    out.push('0');
    out.push(',');
    push_string_value_nip01(&mut out, pubkey_hex);
    out.push(',');
    out.push_str(&created_at.to_string());
    out.push(',');
    out.push_str(&kind.to_string());
    out.push(',');
    push_tags(&mut out, tags);
    out.push(',');
    push_string_value_nip01(&mut out, content);
    out.push(']');
    out
}

// String serialization following NIP-01 rules
// Exactly 7 escaped characters, everything else verbatim (including unlisted control characters <
// 0x20: that is the difference from serde_json).
fn push_string_value_nip01(out: &mut String, s: &str) {
    out.push('"');
    for c in s.chars() {
        match c {
            '\u{0008}' => out.push_str("\\b"),
            '\u{0009}' => out.push_str("\\t"),
            '\u{000A}' => out.push_str("\\n"),
            '\u{000C}' => out.push_str("\\f"),
            '\u{000D}' => out.push_str("\\r"),
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            // Verbatim for EVERYTHING else, including the control characters 0x00..0x1F not listed
            // above. This is what the spec requires: a client escaping them as \u00XX would produce
            // a different ID.
            other => out.push(other),
        }
    }
    out.push('"');
}

// Writes a tag array (array of string arrays) straight into the buffer, with the same compact
// formatting as the rest. No trailing commas, no spaces.
fn push_tags(out: &mut String, tags: &[Vec<String>]) {
    out.push('[');
    for (i, tag) in tags.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push('[');
        for (j, s) in tag.iter().enumerate() {
            if j > 0 {
                out.push(',');
            }
            push_string_value_nip01(out, s);
        }
        out.push(']');
    }
    out.push(']');
}

fn push_key(out: &mut String, key: &str) {
    out.push('"');
    out.push_str(key);
    out.push_str("\":");
}

// Internal API for integration tests
#[cfg(feature = "_test_internals")]
pub mod test_api {
    // Re-exposes the canonical serialization so integration tests can check bit-for-bit parity with
    // external vectors (relay dumps, other Nostr clients).
    pub fn serialize_for_id(
        pubkey_hex: &str,
        created_at: u64,
        kind: u32,
        tags: &[Vec<String>],
        content: &str,
    ) -> String {
        super::serialize_for_id(pubkey_hex, created_at, kind, tags, content)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::nostr::keys::generate_random_identity;

    // Canonical serialization: basic cases
    #[test]
    fn canonical_empty_content_no_tags() {
        let s = serialize_for_id(
            "0000000000000000000000000000000000000000000000000000000000000000",
            1234567890,
            1,
            &[],
            "",
        );
        assert_eq!(
            s,
            "[0,\"0000000000000000000000000000000000000000000000000000000000000000\",1234567890,1,[],\"\"]"
        );
    }

    #[test]
    fn canonical_simple_content() {
        let s = serialize_for_id("abc", 100, 1, &[], "hello");
        assert_eq!(s, r#"[0,"abc",100,1,[],"hello"]"#);
    }

    #[test]
    fn canonical_content_with_escaped_chars() {
        // Each NIP-01 special character → its escape sequence.
        let s = serialize_for_id("pk", 1, 1, &[], "a\nb\"c\\d\re\tf\x08g\x0Ch");
        assert_eq!(
            s,
            r#"[0,"pk",1,1,[],"a\nb\"c\\d\re\tf\bg\fh"]"#
        );
    }

    #[test]
    fn canonical_content_control_chars_verbatim() {
        // 0x01 is a control character < 0x20 NOT among the 7 to escape. It must pass through
        // verbatim (standard JSON would escape it as \u0001).
        let s = serialize_for_id("pk", 1, 1, &[], "\x01");
        assert_eq!(s, "[0,\"pk\",1,1,[],\"\x01\"]");
        assert!(s.contains('\x01'), "character 0x01 must stay raw");
        assert!(!s.contains("\\u0001"), "NO \\u escape for 0x01");
    }

    #[test]
    fn canonical_content_unicode_verbatim() {
        // Raw UTF-8 for non-ASCII characters, no \u****.
        let s = serialize_for_id("pk", 1, 1, &[], "café éàü 日本");
        assert!(s.contains("café éàü 日本"), "UTF-8 must stay raw");
        assert!(!s.contains("\\u"), "no \\u escape expected");
    }

    #[test]
    fn canonical_tags_serialization() {
        let tags = vec![
            vec!["p".to_string(), "abcdef".to_string()],
            vec!["e".to_string(), "12345".to_string(), "wss://relay".to_string()],
        ];
        let s = serialize_for_id("pk", 100, 1, &tags, "");
        assert_eq!(
            s,
            r#"[0,"pk",100,1,[["p","abcdef"],["e","12345","wss://relay"]],""]"#
        );
    }

    #[test]
    fn canonical_empty_tags_array() {
        let s = serialize_for_id("pk", 1, 1, &[], "");
        assert!(s.contains(",[],"), "empty tags = [] between commas");
    }

    // Stable ID
    #[test]
    fn same_inputs_same_id() {
        let ue = UnsignedEvent::new("00".repeat(32), 100, 1, vec![], "hi".into());
        let id1 = ue.clone().compute_id();
        let id2 = ue.compute_id();
        assert_eq!(id1, id2);
    }

    #[test]
    fn different_content_different_id() {
        let a = UnsignedEvent::new("00".repeat(32), 100, 1, vec![], "hi".into());
        let b = UnsignedEvent::new("00".repeat(32), 100, 1, vec![], "ho".into());
        assert_ne!(a.compute_id(), b.compute_id());
    }

    #[test]
    fn different_created_at_different_id() {
        let a = UnsignedEvent::new("00".repeat(32), 100, 1, vec![], "hi".into());
        let b = UnsignedEvent::new("00".repeat(32), 101, 1, vec![], "hi".into());
        assert_ne!(a.compute_id(), b.compute_id());
    }

    // Signature and verification round trip
    #[test]
    fn sign_and_verify_roundtrip() {
        let id = generate_random_identity().unwrap();
        let ue = UnsignedEvent::new(
            id.pubkey_hex.clone(),
            1700000000,
            1,
            vec![vec!["client".into(), "coura".into()]],
            "Hello from COURA".into(),
        );
        let event = ue.sign(&id.privkey).unwrap();

        assert_eq!(event.id.len(), 64);
        assert_eq!(event.sig.len(), 128);
        assert!(event.verify().unwrap(), "the signature must verify");
    }

    #[test]
    fn verify_rejects_tampered_content() {
        let id = generate_random_identity().unwrap();
        let ue = UnsignedEvent::new(
            id.pubkey_hex.clone(),
            1700000000,
            1,
            vec![],
            "original".into(),
        );
        let mut event = ue.sign(&id.privkey).unwrap();
        // Content changed AFTER signing: the recomputed id will differ from the declared one.
        event.content = "tampered".into();
        assert!(!event.verify().unwrap(), "modified content must be rejected");
    }

    #[test]
    fn verify_rejects_tampered_id() {
        let id = generate_random_identity().unwrap();
        let ue = UnsignedEvent::new(id.pubkey_hex.clone(), 1700000000, 1, vec![], "test".into());
        let mut event = ue.sign(&id.privkey).unwrap();
        // Flip a bit of the id (in its hex encoding: replace one character with another valid one).
        let mut id_bytes = event.id.into_bytes();
        id_bytes[0] = if id_bytes[0] == b'0' { b'1' } else { b'0' };
        event.id = String::from_utf8(id_bytes).unwrap();
        assert!(!event.verify().unwrap(), "modified id must be rejected");
    }

    #[test]
    fn verify_rejects_wrong_pubkey_signature() {
        let alice = generate_random_identity().unwrap();
        let bob = generate_random_identity().unwrap();
        // Event signed by Alice but with Bob's pubkey in the field.
        let ue = UnsignedEvent::new(bob.pubkey_hex.clone(), 1700000000, 1, vec![], "hello".into());
        let event = ue.sign(&alice.privkey).unwrap();
        // The id is computed over Bob's pubkey but signed by Alice → verify_schnorr with Bob's
        // pubkey rejects it.
        assert!(!event.verify().unwrap());
    }

    // JSON to_json
    #[test]
    fn to_json_is_valid_json() {
        let id = generate_random_identity().unwrap();
        let ue = UnsignedEvent::new(
            id.pubkey_hex.clone(),
            1700000000,
            1,
            vec![vec!["client".into(), "coura".into()]],
            "hello".into(),
        );
        let event = ue.sign(&id.privkey).unwrap();
        let json = event.to_json();
        // Parse again with serde_json to confirm it is valid JSON a relay would accept.
        let reparsed: Event =
            serde_json::from_str(&json).expect("the produced JSON must parse again");
        assert_eq!(reparsed, event);
        // Parse again, then check the signature again, to make sure no bits were lost on the way.
        assert!(reparsed.verify().unwrap());
    }

    #[test]
    fn to_json_escapes_content_correctly() {
        let id = generate_random_identity().unwrap();
        let ue = UnsignedEvent::new(
            id.pubkey_hex.clone(),
            100,
            1,
            vec![],
            "line1\nline2\"quoted\\slash".into(),
        );
        let event = ue.sign(&id.privkey).unwrap();
        let json = event.to_json();
        assert!(json.contains(r#""content":"line1\nline2\"quoted\\slash""#));
    }

    // Full event with tags and Unicode: build, serialize, parse, verify
    #[test]
    fn full_event_with_tags_and_unicode_roundtrip() {
        // Event built with a random key pair using the already tested pieces (nostr::keys +
        // canonical serializer): a non-regression test that they produce a consistent, parsable,
        // verifiable event. Cross-client parity is covered by the vectors in
        // tests/nip01_event_parity.rs.
        let id = generate_random_identity().unwrap();
        let ue = UnsignedEvent::new(
            id.pubkey_hex.clone(),
            1700000000,
            1,
            vec![
                vec!["e".into(), "a".repeat(64), "wss://relay.example".into()],
                vec!["p".into(), "b".repeat(64)],
            ],
            "Message with tags and unicode: café 日本".into(),
        );
        let event = ue.sign(&id.privkey).unwrap();

        // 1. Parse again with serde_json → must stay equivalent
        let json = event.to_json();
        let parsed: Event = serde_json::from_str(&json).unwrap();
        assert_eq!(parsed, event);

        // 2. Verify succeeds
        assert!(parsed.verify().unwrap());

        // 3. Modified content makes the id diverge → verify fails
        let mut altered = parsed;
        altered.content.push('.');
        assert!(!altered.verify().unwrap());
    }
}
