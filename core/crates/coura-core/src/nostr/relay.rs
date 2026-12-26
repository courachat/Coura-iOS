// Nostr relay discovery and management.
//
// Three groups of features:
//
//   1. NIP-65 (kind=10002): Relay List Metadata.
//      Each user publishes the list of their preferred read and/or write relays. This is what is
//      read on a contact to know where to find them, and what we publish about ourselves so others
//      find us.
//      Spec: https://github.com/nostr-protocol/nips/blob/master/65.md
//
//   2. NIP-17 (kind=10050): Relay List for DMs.
//      Specific to private messages: on which relays the recipient prefers to receive gift wraps
//      (kind=1059). A client sending a DM MUST publish the wrap there and nowhere else, or the
//      recipient may never see it.
//      Spec: https://github.com/nostr-protocol/nips/blob/master/17.md
//
//   3. Signed bootstrap (COURA-specific).
//      On first launch the app has no identity, so no NIP-65 list to fetch. It needs an initial set
//      of "trusted" relays, either hardcoded in the app OR distributed through a separate channel.
//      The bootstrap is a NIP-65 event SIGNED BY A KNOWN KEY (the project key, bundled in the app).
//      The core provides `verify_bootstrap_from_trusted`, which:
//        (a) checks the event's Schnorr signature
//        (b) checks that event.pubkey == the expected trusted key
//        (c) checks that the event id matches its fields
//        (d) extracts the relay list
//      This protects against an attacker who intercepted and modified a bootstrap (malicious relays
//      added).
//
// What this module does NOT do (left to the platform):
//   - Open/maintain WebSockets
//   - Fetch the initial bootstrap over HTTP (HttpClient trait)
//   - Persist the relay list (Storage trait)
//   - Choose which relay to route to (round-robin, priorities): app logic

use crate::error::{CouraError, CouraResult};
use crate::nostr::event::{Event, UnsignedEvent};

// Official NIP kinds, fixed by the specs, never to be changed.
pub const KIND_RELAY_LIST_METADATA: u32 = 10002;
pub const KIND_DM_RELAYS: u32 = 10050;

// NIP-65 relay marker
// A relay in a NIP-65 list can be marked for reading, writing, or both (no marker = read+write by
// default). This separates relays "where I publish my notes" (write) from those "where I fetch
// other people's notes" (read), for relays that accept writes but are slow to read, or the other
// way around.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RelayMarker {
    Read,
    Write,
    ReadWrite,
}

impl RelayMarker {
    fn from_tag_marker(s: Option<&str>) -> Self {
        match s {
            Some("read") => RelayMarker::Read,
            Some("write") => RelayMarker::Write,
            // Missing OR unknown value → read+write (NIP-65). Unknown values are tolerated rather
            // than rejected, so a future spec addition does not get legitimate entries rejected.
            _ => RelayMarker::ReadWrite,
        }
    }

    fn to_tag_marker(&self) -> Option<&'static str> {
        match self {
            RelayMarker::Read => Some("read"),
            RelayMarker::Write => Some("write"),
            // ReadWrite → no 3rd word in the tag (spec convention).
            RelayMarker::ReadWrite => None,
        }
    }
}

// A relay in a NIP-65 list
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RelayInfo {
    pub url: String,
    pub marker: RelayMarker,
}

// Relay URL validation
// Checks that a string looks like an acceptable Nostr relay URL. Does not replace the transport's
// own validation (a URL can be well formed but point to an unreachable relay), but blocks obvious
// injection or corruption.
//
// Rules:
//   - Starts with "wss://" or "ws://" (case-insensitive)
//   - Total length between 8 and 512 characters
//   - No control characters (0x00..0x1F, 0x7F)
//   - No spaces
//   - The host after the scheme is not empty
pub fn is_valid_relay_url(url: &str) -> bool {
    if !(8..=512).contains(&url.len()) {
        return false;
    }
    let lower = url.to_ascii_lowercase();
    let host_start = if let Some(rest) = lower.strip_prefix("wss://") {
        6 + rest.chars().next().map(|_| 0).unwrap_or(1)
    } else if let Some(rest) = lower.strip_prefix("ws://") {
        5 + rest.chars().next().map(|_| 0).unwrap_or(1)
    } else {
        return false;
    };
    // The host must contain at least one character that is neither '/' nor ':'.
    let after_scheme = &url[host_start..];
    if after_scheme.is_empty() {
        return false;
    }
    // No control character or space anywhere.
    for c in url.chars() {
        if c.is_control() || c == ' ' {
            return false;
        }
    }
    // Extract the host (up to the first '/', ':' or '?').
    let host: String = after_scheme
        .chars()
        .take_while(|&c| c != '/' && c != ':' && c != '?' && c != '#')
        .collect();
    if host.is_empty() {
        return false;
    }
    true
}

// NIP-65: parses a kind=10002 event into a relay list
// Ignores non-"r" tags and entries with an invalid URL (rather than rejecting the whole event for
// one bad tag). Rejects the whole event if the kind does not match.
pub fn parse_nip65_relay_list(event: &Event) -> CouraResult<Vec<RelayInfo>> {
    if event.kind != KIND_RELAY_LIST_METADATA {
        return Err(CouraError::InvalidFormat);
    }
    let mut out = Vec::new();
    for tag in &event.tags {
        if tag.len() < 2 {
            continue;
        }
        if tag[0] != "r" {
            continue;
        }
        let url = tag[1].trim().to_string();
        if !is_valid_relay_url(&url) {
            continue;
        }
        let marker = RelayMarker::from_tag_marker(tag.get(2).map(|s| s.as_str()));
        out.push(RelayInfo { url, marker });
    }
    Ok(out)
}

// NIP-65: builds an unsigned kind=10002 event
// Returns an UnsignedEvent ready to be signed with the author's private key. The content is left
// empty like most clients do: the spec allows it, only the tags carry the information.
pub fn build_nip65_relay_list(
    relays: &[RelayInfo],
    author_pubkey_hex: &str,
    now_secs: u64,
) -> CouraResult<UnsignedEvent> {
    if author_pubkey_hex.len() != 64 || hex::decode(author_pubkey_hex).is_err() {
        return Err(CouraError::InvalidKey);
    }
    let mut tags: Vec<Vec<String>> = Vec::with_capacity(relays.len());
    for r in relays {
        if !is_valid_relay_url(&r.url) {
            return Err(CouraError::InvalidFormat);
        }
        let mut tag = vec!["r".to_string(), r.url.clone()];
        if let Some(marker) = r.marker.to_tag_marker() {
            tag.push(marker.to_string());
        }
        tags.push(tag);
    }
    Ok(UnsignedEvent::new(
        author_pubkey_hex.to_string(),
        now_secs,
        KIND_RELAY_LIST_METADATA,
        tags,
        String::new(),
    ))
}

// NIP-17: parses a kind=10050 event into a list of DM relay URLs
// Different format from NIP-65: the tags are ["relay", "wss://..."] (not ["r", ...]). A single
// category (no read/write marker): every listed relay receives gift wraps.
pub fn parse_nip17_dm_relays(event: &Event) -> CouraResult<Vec<String>> {
    if event.kind != KIND_DM_RELAYS {
        return Err(CouraError::InvalidFormat);
    }
    let mut out = Vec::new();
    for tag in &event.tags {
        if tag.len() < 2 {
            continue;
        }
        if tag[0] != "relay" {
            continue;
        }
        let url = tag[1].trim().to_string();
        if !is_valid_relay_url(&url) {
            continue;
        }
        out.push(url);
    }
    Ok(out)
}

// NIP-17: builds an unsigned kind=10050 event
pub fn build_nip17_dm_relays(
    urls: &[String],
    author_pubkey_hex: &str,
    now_secs: u64,
) -> CouraResult<UnsignedEvent> {
    if author_pubkey_hex.len() != 64 || hex::decode(author_pubkey_hex).is_err() {
        return Err(CouraError::InvalidKey);
    }
    let mut tags: Vec<Vec<String>> = Vec::with_capacity(urls.len());
    for url in urls {
        if !is_valid_relay_url(url) {
            return Err(CouraError::InvalidFormat);
        }
        tags.push(vec!["relay".to_string(), url.clone()]);
    }
    Ok(UnsignedEvent::new(
        author_pubkey_hex.to_string(),
        now_secs,
        KIND_DM_RELAYS,
        tags,
        String::new(),
    ))
}

// Signed bootstrap (COURA-specific)
// A bootstrap is ONE NIP-65 EVENT SIGNED BY THE PROJECT'S TRUSTED KEY. No custom format: NIP-65 is
// reused as is, with an extra "the author must be the expected key" check.
//
// This function combines the three required checks:
//   1. The Schnorr signature is valid (event.verify())
//   2. The event id matches its fields (protects against an event modified after signing)
//   3. event.pubkey == trusted_pubkey_hex (protects against an event signed by anyone else)
//
// The first two are in event.verify(); the third is specific to the bootstrap flow and done here.
//
// Returns the extracted list if everything checks out, a typed error otherwise.
pub fn verify_bootstrap_from_trusted(
    bootstrap_event: &Event,
    trusted_pubkey_hex: &str,
) -> CouraResult<Vec<RelayInfo>> {
    // Trusted key format: hardcoded in the app, but checked anyway so a config bug never turns into
    // a silent "OK".
    if trusted_pubkey_hex.len() != 64 || hex::decode(trusted_pubkey_hex).is_err() {
        return Err(CouraError::InvalidKey);
    }
    // 1+2. Check signature + id consistency.
    if !bootstrap_event.verify()? {
        return Err(CouraError::SignatureFailed);
    }
    // 3. Check that the author is the trusted key. Plain string comparison: both are canonical
    //    lowercase hex (verify guaranteed it for event.pubkey). Constant time does not matter here:
    //    the trusted pubkey is public by nature.
    if bootstrap_event.pubkey != trusted_pubkey_hex {
        return Err(CouraError::SignatureFailed);
    }
    // 4. Extract the relay list from the NIP-65 tags.
    parse_nip65_relay_list(bootstrap_event)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::nostr::keys::generate_random_identity;

    // URL validation
    #[test]
    fn valid_relay_urls() {
        for url in [
            "wss://relay.damus.io",
            "wss://nos.lol",
            "wss://relay.snort.social",
            "ws://localhost:7777",
            "wss://relay.example.com/path",
            "wss://relay.example.com:8080",
            "WSS://RELAY.EXAMPLE.COM", // case-insensitive scheme
        ] {
            assert!(is_valid_relay_url(url), "should be valid: {url}");
        }
    }

    #[test]
    fn invalid_relay_urls() {
        for url in [
            "",
            "http://relay.example.com", // no HTTP
            "https://relay.example.com", // no HTTPS
            "relay.example.com", // no scheme
            "wss://", // empty host
            "wss:///", // empty host
            "wss:// relay.io", // space
            "wss://relay\nio", // control character
            "wss://relay\x01io", // control character
            "ws", // too short
        ] {
            assert!(!is_valid_relay_url(url), "should be invalid: {url:?}");
        }
    }

    #[test]
    fn oversized_url_rejected() {
        let long = format!("wss://{}", "a".repeat(600));
        assert!(!is_valid_relay_url(&long));
    }

    // NIP-65 round trip
    #[test]
    fn nip65_build_sign_parse_roundtrip() {
        let id = generate_random_identity().unwrap();
        let relays = vec![
            RelayInfo {
                url: "wss://relay.damus.io".into(),
                marker: RelayMarker::ReadWrite,
            },
            RelayInfo {
                url: "wss://nos.lol".into(),
                marker: RelayMarker::Read,
            },
            RelayInfo {
                url: "wss://writeonly.example".into(),
                marker: RelayMarker::Write,
            },
        ];
        let ue = build_nip65_relay_list(&relays, &id.pubkey_hex, 1700000000).unwrap();
        let event = ue.sign(&id.privkey).unwrap();
        assert!(event.verify().unwrap());

        let parsed = parse_nip65_relay_list(&event).unwrap();
        assert_eq!(parsed, relays);
    }

    #[test]
    fn nip65_parse_rejects_wrong_kind() {
        let id = generate_random_identity().unwrap();
        let ue = UnsignedEvent::new(id.pubkey_hex.clone(), 100, 1, vec![], "note".into());
        let event = ue.sign(&id.privkey).unwrap();
        assert!(matches!(
            parse_nip65_relay_list(&event),
            Err(CouraError::InvalidFormat)
        ));
    }

    #[test]
    fn nip65_ignores_non_r_tags_and_bad_urls() {
        // A mixed event: a few valid "r" tags, a few other tag types, a few malformed URLs. Parsing
        // must keep the valid ones and ignore the rest, without rejecting the whole event.
        let id = generate_random_identity().unwrap();
        let ue = UnsignedEvent::new(
            id.pubkey_hex.clone(),
            100,
            KIND_RELAY_LIST_METADATA,
            vec![
                vec!["r".into(), "wss://valid1.example".into()],
                vec!["p".into(), "b".repeat(64)], // ignored (not an "r")
                vec!["r".into(), "http://invalid.example".into()], // ignored (wrong scheme)
                vec!["r".into(), "wss://valid2.example".into(), "read".into()],
                vec!["r".into()], // ignored (no URL)
            ],
            "".into(),
        );
        let event = ue.sign(&id.privkey).unwrap();
        let parsed = parse_nip65_relay_list(&event).unwrap();
        assert_eq!(parsed.len(), 2);
        assert_eq!(parsed[0].url, "wss://valid1.example");
        assert_eq!(parsed[0].marker, RelayMarker::ReadWrite);
        assert_eq!(parsed[1].url, "wss://valid2.example");
        assert_eq!(parsed[1].marker, RelayMarker::Read);
    }

    #[test]
    fn nip65_unknown_marker_treated_as_readwrite() {
        // An unknown marker (from a future spec extension) must not make parsing fail: treated as
        // ReadWrite, forward-compatible.
        let id = generate_random_identity().unwrap();
        let ue = UnsignedEvent::new(
            id.pubkey_hex.clone(),
            100,
            KIND_RELAY_LIST_METADATA,
            vec![vec![
                "r".into(),
                "wss://relay.example".into(),
                "future-mode".into(),
            ]],
            "".into(),
        );
        let event = ue.sign(&id.privkey).unwrap();
        let parsed = parse_nip65_relay_list(&event).unwrap();
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].marker, RelayMarker::ReadWrite);
    }

    #[test]
    fn nip65_build_rejects_invalid_url() {
        let id = generate_random_identity().unwrap();
        let relays = vec![RelayInfo {
            url: "http://not-a-relay.example".into(),
            marker: RelayMarker::ReadWrite,
        }];
        assert!(matches!(
            build_nip65_relay_list(&relays, &id.pubkey_hex, 100),
            Err(CouraError::InvalidFormat)
        ));
    }

    #[test]
    fn nip65_build_rejects_bad_pubkey() {
        let relays = vec![RelayInfo {
            url: "wss://relay.example".into(),
            marker: RelayMarker::ReadWrite,
        }];
        assert!(matches!(
            build_nip65_relay_list(&relays, "not-hex", 100),
            Err(CouraError::InvalidKey)
        ));
    }

    // NIP-17 (kind=10050) round trip
    #[test]
    fn nip17_dm_relays_roundtrip() {
        let id = generate_random_identity().unwrap();
        let urls = vec![
            "wss://inbox.nostr.wine".to_string(),
            "wss://relay.dm.example".to_string(),
        ];
        let ue = build_nip17_dm_relays(&urls, &id.pubkey_hex, 1700000000).unwrap();
        let event = ue.sign(&id.privkey).unwrap();
        assert!(event.verify().unwrap());
        assert_eq!(event.kind, KIND_DM_RELAYS);

        let parsed = parse_nip17_dm_relays(&event).unwrap();
        assert_eq!(parsed, urls);
    }

    #[test]
    fn nip17_parse_rejects_wrong_kind() {
        let id = generate_random_identity().unwrap();
        // A NIP-65 event is NOT a NIP-17 one and the two must not be mixed: the NIP-65 tag is "r",
        // the NIP-17 tag is "relay", and the kinds differ.
        let ue = UnsignedEvent::new(
            id.pubkey_hex.clone(),
            100,
            KIND_RELAY_LIST_METADATA, // NIP-65, not NIP-17
            vec![vec!["relay".into(), "wss://relay.example".into()]],
            "".into(),
        );
        let event = ue.sign(&id.privkey).unwrap();
        assert!(matches!(
            parse_nip17_dm_relays(&event),
            Err(CouraError::InvalidFormat)
        ));
    }

    // Signed bootstrap
    #[test]
    fn bootstrap_verify_ok_with_trusted_key() {
        let trusted = generate_random_identity().unwrap();
        let relays = vec![
            RelayInfo {
                url: "wss://bootstrap1.coura.app".into(),
                marker: RelayMarker::ReadWrite,
            },
            RelayInfo {
                url: "wss://bootstrap2.coura.app".into(),
                marker: RelayMarker::ReadWrite,
            },
        ];
        let ue = build_nip65_relay_list(&relays, &trusted.pubkey_hex, 1700000000).unwrap();
        let bootstrap_event = ue.sign(&trusted.privkey).unwrap();

        let parsed =
            verify_bootstrap_from_trusted(&bootstrap_event, &trusted.pubkey_hex).unwrap();
        assert_eq!(parsed, relays);
    }

    #[test]
    fn bootstrap_rejects_wrong_signer() {
        // An attacker who signed a syntactically valid bootstrap, but with their own key instead of
        // the COURA project key.
        let attacker = generate_random_identity().unwrap();
        let trusted = generate_random_identity().unwrap();
        let malicious_relays = vec![RelayInfo {
            url: "wss://relay.malicieux.example".into(),
            marker: RelayMarker::ReadWrite,
        }];
        let ue = build_nip65_relay_list(&malicious_relays, &attacker.pubkey_hex, 100).unwrap();
        let bootstrap_event = ue.sign(&attacker.privkey).unwrap();

        // Valid Schnorr signature, but SIGNED BY ATTACKER, not TRUSTED.
        let res = verify_bootstrap_from_trusted(&bootstrap_event, &trusted.pubkey_hex);
        assert!(
            matches!(res, Err(CouraError::SignatureFailed)),
            "an attacker signature must be rejected by verify_bootstrap"
        );
    }

    #[test]
    fn bootstrap_rejects_tampered_relay_list() {
        // An attacker who intercepted a legitimately signed bootstrap and added a malicious relay
        // to the tags AFTER signing. event.verify() must detect it (the recomputed id differs).
        let trusted = generate_random_identity().unwrap();
        let orig_relays = vec![RelayInfo {
            url: "wss://legitime.coura.app".into(),
            marker: RelayMarker::ReadWrite,
        }];
        let ue = build_nip65_relay_list(&orig_relays, &trusted.pubkey_hex, 100).unwrap();
        let mut tampered = ue.sign(&trusted.privkey).unwrap();

        // Injecting the rogue relay.
        tampered
            .tags
            .push(vec!["r".into(), "wss://relay.pirate.example".into()]);

        let res = verify_bootstrap_from_trusted(&tampered, &trusted.pubkey_hex);
        assert!(
            matches!(res, Err(CouraError::SignatureFailed)),
            "tampering after signing must be detected"
        );
    }

    #[test]
    fn bootstrap_rejects_invalid_trusted_pubkey() {
        // The trusted key itself is malformed (app config bug): refuse rather than accept anything.
        let trusted = generate_random_identity().unwrap();
        let relays = vec![RelayInfo {
            url: "wss://relay.example".into(),
            marker: RelayMarker::ReadWrite,
        }];
        let ue = build_nip65_relay_list(&relays, &trusted.pubkey_hex, 100).unwrap();
        let event = ue.sign(&trusted.privkey).unwrap();

        assert!(matches!(
            verify_bootstrap_from_trusted(&event, "not-hex"),
            Err(CouraError::InvalidKey)
        ));
        assert!(matches!(
            verify_bootstrap_from_trusted(&event, "abcd"), // too short
            Err(CouraError::InvalidKey)
        ));
    }

    #[test]
    fn bootstrap_rejects_wrong_kind() {
        // Event signed by the right key, but not kind=10002. Must be rejected by the internal
        // parse_nip65_relay_list layer.
        let trusted = generate_random_identity().unwrap();
        let ue = UnsignedEvent::new(
            trusted.pubkey_hex.clone(),
            100,
            1, // kind=1 = public note, not a relay list
            vec![vec!["r".into(), "wss://relay.example".into()]],
            "".into(),
        );
        let event = ue.sign(&trusted.privkey).unwrap();
        assert!(matches!(
            verify_bootstrap_from_trusted(&event, &trusted.pubkey_hex),
            Err(CouraError::InvalidFormat)
        ));
    }

    #[test]
    fn bootstrap_empty_relay_list_accepted() {
        // Edge case: a signed bootstrap with no relay. Accepted rather than rejected: the caller
        // decides whether that means "purge" or "empty, keep the current list". The signature is
        // still valid; only the content is empty.
        let trusted = generate_random_identity().unwrap();
        let ue = build_nip65_relay_list(&[], &trusted.pubkey_hex, 100).unwrap();
        let event = ue.sign(&trusted.privkey).unwrap();
        let parsed = verify_bootstrap_from_trusted(&event, &trusted.pubkey_hex).unwrap();
        assert!(parsed.is_empty());
    }
}
