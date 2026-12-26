// NIP-01 event ID parity vectors.
//
// Each case below was computed by an independent Python implementation of the NIP-01 serialization
// rules. A different id would mean our serialization diverges from another compliant client (relays
// would silently reject the events for "id mismatch").
//
// Covered cases:
//   1. Minimal event (all zeros, kind 0, empty content)
//   2. Standard kind=1 event (simple message)
//   3. Event with several tags and a 3-tuple (relay hint)
//   4. Multibyte Unicode content (café, kanji, 4-byte emoji)
//   5. Control character 0x01 (NOT escaped, verbatim): the case that sets NIP-01 apart from
//      standard serde_json
//   6. The 7 mandatory escape characters in a row

use coura_core::nostr::event::test_api;

struct Vec01<'a> {
    label: &'a str,
    pubkey: &'a str,
    created_at: u64,
    kind: u32,
    tags: Vec<Vec<String>>,
    content: &'a str,
    expected_id_hex: &'a str,
}

// The content of each vector is part of its expected id: never edit or translate it.
fn vectors() -> Vec<Vec01<'static>> {
    vec![
        Vec01 {
            label: "minimal all-zeros kind=0",
            pubkey: "0000000000000000000000000000000000000000000000000000000000000000",
            created_at: 0,
            kind: 0,
            tags: vec![],
            content: "",
            expected_id_hex: "d23368f79cfcdd3ade5259fed1b761a9810fbbf55bc4a2d3dbbecd1d19a86b81",
        },
        Vec01 {
            label: "standard kind=1 hello",
            pubkey: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            created_at: 1700000000,
            kind: 1,
            tags: vec![],
            content: "hello",
            expected_id_hex: "bb46df8e0d14e08773c7c6c88dfbb0925e6432048a2f2e82592afa415462d62a",
        },
        Vec01 {
            label: "with several tags + relay hint",
            pubkey: "cafebabecafebabecafebabecafebabecafebabecafebabecafebabecafebabe",
            created_at: 1234567890,
            kind: 1,
            tags: vec![
                vec!["e".into(), "a".repeat(64)],
                vec!["p".into(), "b".repeat(64), "wss://relay".into()],
            ],
            content: "message avec tags",
            expected_id_hex: "92d03c17da645f1dae81d49af505ecfa82d3e3f2d0fc90e53781eeae9d777e98",
        },
        Vec01 {
            label: "unicode café/kanji/4-byte emoji",
            pubkey: "deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef",
            created_at: 100,
            kind: 1,
            tags: vec![],
            content: "café éàü 日本 🎉",
            expected_id_hex: "b2d068366e07c992dd41506d5131373dcce939b6629376ab0496d3414696cc88",
        },
        Vec01 {
            label: "control character 0x01 verbatim",
            pubkey: "1111111111111111111111111111111111111111111111111111111111111111",
            created_at: 500,
            kind: 30078,
            tags: vec![],
            content: "control\u{01}byte",
            expected_id_hex: "7909dd8f5f87cb38592baa14ea5b9c67c5d0056aac6ce4a32c9a068674732b35",
        },
        Vec01 {
            label: "the 7 mandatory escapes in a row",
            pubkey: "2222222222222222222222222222222222222222222222222222222222222222",
            created_at: 100,
            kind: 1,
            tags: vec![],
            content: "\u{08}\t\n\u{0c}\r\"\\",
            expected_id_hex: "72b8094a51c81f6b29d426b3ee9cb5827752569ed09c16d4cdee0cef57ce05b9",
        },
    ]
}

#[test]
fn nip01_event_id_matches_external_reference() {
    use sha2::{Digest, Sha256};

    let mut failures = 0usize;
    for v in vectors() {
        let canonical = test_api::serialize_for_id(
            v.pubkey,
            v.created_at,
            v.kind,
            &v.tags,
            v.content,
        );
        let hash = Sha256::digest(canonical.as_bytes());
        let got_id = hex::encode(hash);

        if got_id != v.expected_id_hex {
            failures += 1;
            eprintln!("[{}] mismatch:", v.label);
            eprintln!("  canonical produced: {canonical:?}");
            eprintln!("  expected: {}", v.expected_id_hex);
            eprintln!("  got:      {got_id}");
        }
    }
    assert_eq!(failures, 0, "{failures} mismatching vector(s), see above");
}
