// Blossom authentication (BUD-01, BUD-02, BUD-11).
//
// Blossom (https://github.com/hzrd149/blossom) is a blob (binary file) hosting mechanism for Nostr:
// a client uploads a blob to a Blossom server, which serves it back by its SHA-256 hash. Every
// sensitive operation (upload, delete, listing my own uploads) requires an authorization signed
// with the user's Nostr key.
//
// Role of this module
//
// The core builds:
//   1. The SHA-256 hash of the blob (streamed, to stay OOM-resistant)
//   2. The Nostr-signed kind=24242 authorization event
//   3. The standard base64 string to put in the HTTP header `Authorization: Nostr <string>`
//
// What this module does NOT do:
//   - The HTTP requests themselves
//   - Encrypting the blob content (files:: module)
//   - Parsing the Blob Descriptor JSON returned by the server (the app does it with its JSON
//     library)
//   - Choosing the Blossom server (URL given by the app, or bootstrap)
//
// Authorization format (BUD-11)
//
// Signed Nostr event:
//   kind    = 24242
//   content = human-readable string ("Upload Blob", etc.)
//   tags    = [
//     ["t", "<action>"],           // upload | get | delete | list
//     ["expiration", "<unix>"],    // NIP-40, must be in the future
//     ["x", "<sha256 hex>"],       // required for upload/delete, optional for get
//     ["server", "<domain>"],      // optional: scope to a given server
//   ]
//
// Encoded as standard base64 (with padding) and sent in the header: `Authorization: Nostr
// <base64>`.

use crate::error::{CouraError, CouraResult};
use crate::nostr::event::UnsignedEvent;
use base64::engine::general_purpose::STANDARD;
use base64::Engine as _;
use sha2::{Digest, Sha256};

pub const AUTHORIZATION_KIND: u32 = 24242;

// Blossom action
// The verbs accepted by BUD-11 for the `t` tag. A typed enum rather than a string, so typos cannot
// happen.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BlossomAction {
    Upload,
    Get,
    Delete,
    List,
    Media,
}

impl BlossomAction {
    fn as_tag_value(&self) -> &'static str {
        match self {
            BlossomAction::Upload => "upload",
            BlossomAction::Get => "get",
            BlossomAction::Delete => "delete",
            BlossomAction::List => "list",
            BlossomAction::Media => "media",
        }
    }
}

// Streaming blob hash
// To match the streaming encryption of the files:: module, a chunk-by-chunk hasher is exposed. The
// app can do:
//
//   let mut h = BlobHasher::new();
//   while let Some(chunk) = read_chunk_from_disk() {
//       h.update(chunk);
//   }
//   let hex = h.finalize_hex();
//
// No allocation the size of the file: SHA-256 works on 64-byte blocks internally.
pub struct BlobHasher {
    inner: Sha256,
}

impl BlobHasher {
    pub fn new() -> Self {
        Self {
            inner: Sha256::new(),
        }
    }

    pub fn update(&mut self, chunk: &[u8]) {
        self.inner.update(chunk);
    }

    // Consumes the hasher and returns the 32 raw bytes.
    pub fn finalize(self) -> [u8; 32] {
        let out = self.inner.finalize();
        let mut arr = [0u8; 32];
        arr.copy_from_slice(&out);
        arr
    }

    // Consumes the hasher and returns the lowercase hex representation (64 characters): what goes
    // into the "x" tag and the Blossom resource URL.
    pub fn finalize_hex(self) -> String {
        hex::encode(self.finalize())
    }
}

impl Default for BlobHasher {
    fn default() -> Self {
        Self::new()
    }
}

// One-shot helper for small blobs, instead of new/update/finalize every time.
pub fn blob_hash_hex(bytes: &[u8]) -> String {
    let mut h = BlobHasher::new();
    h.update(bytes);
    h.finalize_hex()
}

// Authorization parameters
// A dedicated struct rather than a pile of parameters, so fields can be added later (new Blossom
// tag, network scope, etc.) without breaking the API. Every optional field has a sensible default.
#[derive(Debug, Clone, Default)]
pub struct AuthorizationParams {
    // Human-readable description (mandatory in BUD-11, may be empty). E.g. "Upload Blob", "Delete
    // old blobs", "List Images"
    pub content: String,

    // SHA-256 hashes (lowercase hex) of the blobs involved.
    //   - upload/delete : at least one required (BUD-11)
    //   - get           : optional (the server already sees the hash in the URL)
    //   - list          : ignored
    pub blob_hashes_hex: Vec<String>,

    // Server domains to scope to. If empty, the authorization is valid for every server. Useful
    // when the app builds a token that must not be reusable anywhere but one server. Format: bare
    // domain (`cdn.example.com`), not a full URL.
    pub server_domains: Vec<String>,
}

// Building the authorization
// Takes the action, the parameters, the creation timestamp (typically `now`) and the expiration
// (typically `now + 60`, short because the authorization is for a single HTTP call), plus the
// user's Nostr privkey.
//
// Returns the standard base64 string to put in the header, NOT the full header. The app does:
//   let value = build_authorization_header_value(...)?;
//   request.set_header("Authorization", format!("Nostr {value}"));
pub fn build_authorization_header_value(
    action: BlossomAction,
    params: &AuthorizationParams,
    author_pubkey_hex: &str,
    author_privkey: &[u8],
    created_at_secs: u64,
    expiration_secs: u64,
) -> CouraResult<String> {
    // Consistency checks BEFORE signing: no point signing an event the server will reject.
    if author_privkey.len() != 32 {
        return Err(CouraError::InvalidKey);
    }
    if author_pubkey_hex.len() != 64 || hex::decode(author_pubkey_hex).is_err() {
        return Err(CouraError::InvalidKey);
    }
    if expiration_secs <= created_at_secs {
        // The spec requires the expiration to be in the future. Refuse now rather than produce a
        // token that will be rejected.
        return Err(CouraError::InvalidFormat);
    }
    // Upload and delete require at least one "x" tag (BUD-11).
    match action {
        BlossomAction::Upload | BlossomAction::Delete => {
            if params.blob_hashes_hex.is_empty() {
                return Err(CouraError::InvalidFormat);
            }
        }
        _ => {}
    }
    // Check the format of each hash present.
    for h in &params.blob_hashes_hex {
        if h.len() != 64 || hex::decode(h).is_err() {
            return Err(CouraError::InvalidFormat);
        }
        // Spec: lowercase hex only.
        if h.chars().any(|c| c.is_ascii_uppercase()) {
            return Err(CouraError::InvalidFormat);
        }
    }
    // Basic domain validation (no URL, no space, lowercase).
    for d in &params.server_domains {
        if d.is_empty() || d.len() > 253 {
            return Err(CouraError::InvalidFormat);
        }
        if d.contains(' ')
            || d.contains('/')
            || d.contains(':')
            || d.chars().any(|c| c.is_ascii_uppercase())
        {
            return Err(CouraError::InvalidFormat);
        }
    }
    // Soft limit on the content length: 100 KB of content in an HTTP header goes nowhere.
    if params.content.len() > 256 {
        return Err(CouraError::InvalidFormat);
    }

    // Tags in spec order: t first, expiration, then x and server (free order for repeated ones).
    let mut tags: Vec<Vec<String>> = Vec::new();
    tags.push(vec!["t".to_string(), action.as_tag_value().to_string()]);
    tags.push(vec!["expiration".to_string(), expiration_secs.to_string()]);
    for h in &params.blob_hashes_hex {
        tags.push(vec!["x".to_string(), h.clone()]);
    }
    for d in &params.server_domains {
        tags.push(vec!["server".to_string(), d.clone()]);
    }

    // Build and sign through the existing NIP-01 pipeline.
    let unsigned = UnsignedEvent::new(
        author_pubkey_hex.to_string(),
        created_at_secs,
        AUTHORIZATION_KIND,
        tags,
        params.content.clone(),
    );
    let signed = unsigned.sign(author_privkey)?;

    // Serialize as canonical JSON (same serializer as for Nostr relays, so it is consistent).
    let json = signed.to_json();

    // Encode as standard base64 with padding: Blossom servers reject base64url and expect the
    // standard alphabet, like the reference Nostr clients.
    Ok(STANDARD.encode(json.as_bytes()))
}

// Decoding, for inspection / tests
// The reverse process: takes a standard base64 string, decodes it and returns the event JSON.
// Useful to check what will be sent, for tests, or for a client that receives and inspects one.
pub fn decode_authorization_header_value(value: &str) -> CouraResult<String> {
    let bytes = STANDARD
        .decode(value.as_bytes())
        .map_err(|_| CouraError::InvalidFormat)?;
    String::from_utf8(bytes).map_err(|_| CouraError::InvalidFormat)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::nostr::keys::generate_random_identity;

    // BlobHasher
    #[test]
    fn hasher_matches_oneshot() {
        let payload = b"Hello Blossom";
        let one_shot = blob_hash_hex(payload);
        let mut h = BlobHasher::new();
        h.update(payload);
        let streaming = h.finalize_hex();
        assert_eq!(one_shot, streaming);
    }

    #[test]
    fn hasher_matches_regardless_of_chunking() {
        // Content hashed as one large block or in 3 pieces must give the same hash: required to run
        // encryption and hashing over the same stream.
        let payload: Vec<u8> = (0..10000).map(|i| (i % 256) as u8).collect();
        let single = blob_hash_hex(&payload);

        let mut h = BlobHasher::new();
        h.update(&payload[0..3000]);
        h.update(&payload[3000..7000]);
        h.update(&payload[7000..]);
        assert_eq!(h.finalize_hex(), single);
    }

    #[test]
    fn hasher_matches_known_vector() {
        // Official SHA-256 vector: "abc" →
        // ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
        let out = blob_hash_hex(b"abc");
        assert_eq!(
            out,
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    // Building an upload authorization
    #[test]
    fn build_upload_authorization_produces_valid_event() {
        let identity = generate_random_identity().unwrap();
        let payload = b"test file";
        let hash = blob_hash_hex(payload);

        let params = AuthorizationParams {
            content: "Upload Blob".into(),
            blob_hashes_hex: vec![hash.clone()],
            server_domains: vec![],
        };
        let value = build_authorization_header_value(
            BlossomAction::Upload,
            &params,
            &identity.pubkey_hex,
            &identity.privkey,
            1_700_000_000,
            1_700_000_060,
        )
        .unwrap();

        // Decoding gives back valid JSON.
        let json = decode_authorization_header_value(&value).unwrap();
        assert!(json.contains(r#""kind":24242"#));
        assert!(json.contains(&hash));
        assert!(json.contains(r#""t","upload""#));

        // The JSON parses into a verifiable Event.
        let event: crate::nostr::event::Event = serde_json::from_str(&json).unwrap();
        assert_eq!(event.kind, AUTHORIZATION_KIND);
        assert_eq!(event.pubkey, identity.pubkey_hex);
        assert_eq!(event.created_at, 1_700_000_000);
        assert!(event.verify().unwrap());
    }

    // Upload without a hash is refused
    #[test]
    fn upload_requires_blob_hash() {
        let identity = generate_random_identity().unwrap();
        let params = AuthorizationParams {
            content: "Upload".into(),
            blob_hashes_hex: vec![], // empty
            server_domains: vec![],
        };
        let res = build_authorization_header_value(
            BlossomAction::Upload,
            &params,
            &identity.pubkey_hex,
            &identity.privkey,
            100,
            200,
        );
        assert!(matches!(res, Err(CouraError::InvalidFormat)));
    }

    // Delete without a hash is refused
    #[test]
    fn delete_requires_blob_hash() {
        let identity = generate_random_identity().unwrap();
        let params = AuthorizationParams {
            content: "Delete".into(),
            blob_hashes_hex: vec![],
            server_domains: vec![],
        };
        let res = build_authorization_header_value(
            BlossomAction::Delete,
            &params,
            &identity.pubkey_hex,
            &identity.privkey,
            100,
            200,
        );
        assert!(matches!(res, Err(CouraError::InvalidFormat)));
    }

    // List without a hash is OK (BUD-11)
    #[test]
    fn list_without_hash_ok() {
        let identity = generate_random_identity().unwrap();
        let params = AuthorizationParams {
            content: "List Images".into(),
            blob_hashes_hex: vec![],
            server_domains: vec![],
        };
        let value = build_authorization_header_value(
            BlossomAction::List,
            &params,
            &identity.pubkey_hex,
            &identity.privkey,
            100,
            200,
        )
        .unwrap();
        let json = decode_authorization_header_value(&value).unwrap();
        assert!(json.contains(r#""t","list""#));
    }

    // Get without a hash is OK too (optional in the spec)
    #[test]
    fn get_without_hash_ok() {
        let identity = generate_random_identity().unwrap();
        let params = AuthorizationParams::default();
        let value = build_authorization_header_value(
            BlossomAction::Get,
            &params,
            &identity.pubkey_hex,
            &identity.privkey,
            100,
            200,
        )
        .unwrap();
        let json = decode_authorization_header_value(&value).unwrap();
        assert!(json.contains(r#""t","get""#));
    }

    // Several hashes for uploading several blobs
    #[test]
    fn multiple_x_tags_supported() {
        let identity = generate_random_identity().unwrap();
        let h1 = blob_hash_hex(b"blob1");
        let h2 = blob_hash_hex(b"blob2");
        let params = AuthorizationParams {
            content: "Upload".into(),
            blob_hashes_hex: vec![h1.clone(), h2.clone()],
            server_domains: vec![],
        };
        let value = build_authorization_header_value(
            BlossomAction::Upload,
            &params,
            &identity.pubkey_hex,
            &identity.privkey,
            100,
            200,
        )
        .unwrap();
        let json = decode_authorization_header_value(&value).unwrap();
        assert!(json.contains(&h1));
        assert!(json.contains(&h2));
    }

    // server tag to scope to a given domain
    #[test]
    fn server_tag_included() {
        let identity = generate_random_identity().unwrap();
        let params = AuthorizationParams {
            content: "Upload".into(),
            blob_hashes_hex: vec![blob_hash_hex(b"x")],
            server_domains: vec!["cdn.example.com".into()],
        };
        let value = build_authorization_header_value(
            BlossomAction::Upload,
            &params,
            &identity.pubkey_hex,
            &identity.privkey,
            100,
            200,
        )
        .unwrap();
        let json = decode_authorization_header_value(&value).unwrap();
        assert!(json.contains(r#""server","cdn.example.com""#));
    }

    // The expiration must be in the future
    #[test]
    fn expiration_must_be_after_created_at() {
        let identity = generate_random_identity().unwrap();
        let params = AuthorizationParams {
            content: "".into(),
            blob_hashes_hex: vec![blob_hash_hex(b"x")],
            server_domains: vec![],
        };
        // Expiration == created_at → refused
        let res = build_authorization_header_value(
            BlossomAction::Upload,
            &params,
            &identity.pubkey_hex,
            &identity.privkey,
            100,
            100,
        );
        assert!(matches!(res, Err(CouraError::InvalidFormat)));
        // Expiration < created_at → refused
        let res = build_authorization_header_value(
            BlossomAction::Upload,
            &params,
            &identity.pubkey_hex,
            &identity.privkey,
            100,
            50,
        );
        assert!(matches!(res, Err(CouraError::InvalidFormat)));
    }

    // Input validation
    #[test]
    fn rejects_bad_hash_format() {
        let identity = generate_random_identity().unwrap();
        let params_upper = AuthorizationParams {
            content: "".into(),
            blob_hashes_hex: vec!["ABC".to_string() + &"1".repeat(61)], // uppercase
            server_domains: vec![],
        };
        assert!(matches!(
            build_authorization_header_value(
                BlossomAction::Upload,
                &params_upper,
                &identity.pubkey_hex,
                &identity.privkey,
                100,
                200,
            ),
            Err(CouraError::InvalidFormat)
        ));

        let params_short = AuthorizationParams {
            content: "".into(),
            blob_hashes_hex: vec!["abc".into()],
            server_domains: vec![],
        };
        assert!(build_authorization_header_value(
            BlossomAction::Upload,
            &params_short,
            &identity.pubkey_hex,
            &identity.privkey,
            100,
            200,
        )
        .is_err());
    }

    #[test]
    fn rejects_bad_server_domain() {
        let identity = generate_random_identity().unwrap();
        let hash = blob_hash_hex(b"x");
        for bad_domain in [
            "",
            "http://cdn.example.com", // full URL
            "cdn.example.com/path",         // path
            "cdn.example.com:8080",         // port
            "CDN.EXAMPLE.COM", // uppercase
            "cdn with space.example.com", // space
        ] {
            let params = AuthorizationParams {
                content: "".into(),
                blob_hashes_hex: vec![hash.clone()],
                server_domains: vec![bad_domain.into()],
            };
            let res = build_authorization_header_value(
                BlossomAction::Upload,
                &params,
                &identity.pubkey_hex,
                &identity.privkey,
                100,
                200,
            );
            assert!(
                matches!(res, Err(CouraError::InvalidFormat)),
                "invalid domain wrongly accepted: {bad_domain:?}"
            );
        }
    }

    #[test]
    fn rejects_bad_privkey_length() {
        let params = AuthorizationParams {
            content: "".into(),
            blob_hashes_hex: vec![blob_hash_hex(b"x")],
            server_domains: vec![],
        };
        let res = build_authorization_header_value(
            BlossomAction::Upload,
            &params,
            &"a".repeat(64),
            &[0u8; 16], // too short
            100,
            200,
        );
        assert!(matches!(res, Err(CouraError::InvalidKey)));
    }

    #[test]
    fn rejects_bad_pubkey_format() {
        let identity = generate_random_identity().unwrap();
        let params = AuthorizationParams {
            content: "".into(),
            blob_hashes_hex: vec![blob_hash_hex(b"x")],
            server_domains: vec![],
        };
        let res = build_authorization_header_value(
            BlossomAction::Upload,
            &params,
            "not-hex", // too short, not hex
            &identity.privkey,
            100,
            200,
        );
        assert!(matches!(res, Err(CouraError::InvalidKey)));
    }

    #[test]
    fn rejects_oversized_content() {
        let identity = generate_random_identity().unwrap();
        let params = AuthorizationParams {
            content: "A".repeat(300),
            blob_hashes_hex: vec![blob_hash_hex(b"x")],
            server_domains: vec![],
        };
        let res = build_authorization_header_value(
            BlossomAction::Upload,
            &params,
            &identity.pubkey_hex,
            &identity.privkey,
            100,
            200,
        );
        assert!(matches!(res, Err(CouraError::InvalidFormat)));
    }

    // Standard base64 encoding, decodable into valid event JSON
    #[test]
    fn encoding_is_standard_base64_decodable() {
        let identity = generate_random_identity().unwrap();
        for i in 0u32..20u32 {
            let params = AuthorizationParams {
                content: format!("upload #{i}"),
                blob_hashes_hex: vec![blob_hash_hex(&i.to_be_bytes())],
                server_domains: vec![],
            };
            let value = build_authorization_header_value(
                BlossomAction::Upload,
                &params,
                &identity.pubkey_hex,
                &identity.privkey,
                100 + i as u64,
                200 + i as u64,
            )
            .unwrap();
            // The token must decode as standard base64 into a Nostr event JSON (Blossom servers
            // require it).
            let decoded = STANDARD.decode(value.as_bytes())
                .expect("decodable standard base64");
            let json = String::from_utf8(decoded).expect("valid utf8");
            assert!(json.contains("\"kind\""), "event JSON expected: {json}");
            assert!(json.contains("24242"), "kind 24242 expected: {json}");
        }
    }

    // The signed event passes full NIP-01 verification
    #[test]
    fn signed_event_verifies() {
        let identity = generate_random_identity().unwrap();
        let params = AuthorizationParams {
            content: "test".into(),
            blob_hashes_hex: vec![blob_hash_hex(b"payload")],
            server_domains: vec![],
        };
        let value = build_authorization_header_value(
            BlossomAction::Upload,
            &params,
            &identity.pubkey_hex,
            &identity.privkey,
            1_700_000_000,
            1_700_000_060,
        )
        .unwrap();
        let json = decode_authorization_header_value(&value).unwrap();
        let event: crate::nostr::event::Event = serde_json::from_str(&json).unwrap();
        // Full verify: recomputes the id and checks the Schnorr sig
        assert!(event.verify().unwrap(), "event must pass NIP-01 verify");
    }
}
