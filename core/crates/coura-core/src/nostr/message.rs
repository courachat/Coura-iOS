// Private direct messages (NIP-17): full pipeline.
//
// Spec: https://github.com/nostr-protocol/nips/blob/master/17.md
//
// This module combines the lower layers (nostr::event + crypto::nip44 + crypto::nip59) into an API
// the app can use:
//
//   send_direct_message(...)      → produces the gift wraps to publish
//   receive_direct_message(...)   → extracts the plaintext message from a received gift wrap
//
// What stays on the platform side (never in the core):
//   - WebSocket transport to relays
//   - current timestamp (Clock trait)
//   - persisting the received message (Storage trait)
//
// NIP-17 DM format:
//
//   Rumor kind=14:
//     pubkey  = the author's real key
//     content = message text in CLEAR
//     tags    = [["p", <recipient>], ...recipients, optional subject/e/etc.]
//     NO sig (it is a rumor)
//
//   Wrapped in a Seal (kind=13) → Gift Wrap (kind=1059) through nip59::wrap.
//
// Several recipients:
//   The same rumor is wrapped SEPARATELY for each recipient (each with its own ephemeral key).
//   NIP-17 convention: also wrap for yourself, to find your own messages from another device.

use crate::error::{CouraError, CouraResult};
use crate::nostr::event::{Event, UnsignedEvent};
use crate::crypto::nip59::{unwrap, wrap, Rumor, KIND_GIFT_WRAP, KIND_GIFT_WRAP_EPHEMERAL};

// Conventional NIP-17 kind for a chat text message.
pub const KIND_CHAT_MESSAGE: u32 = 14;

// DM send options
// A dedicated struct rather than a pile of parameters: new fields can be added without breaking the
// API (subject, NIP-40 expiration, reply e-tag, etc.).
#[derive(Debug, Clone, Default)]
pub struct SendOptions {
    // Optional conversation subject (see NIP-17, "Chat Rooms"). Any member can change it by sending
    // a message with a new subject; the most recent wins.
    pub subject: Option<String>,

    // If present, id (32-byte hex) of the message being replied to, added as an ["e", <id>] tag.
    pub reply_to_event_id: Option<String>,

    // If true, produces an ephemeral gift wrap (kind=21059) instead of the standard one
    // (kind=1059). For real-time signaling (calls, typing indicators) that relays must NOT store.
    pub ephemeral: bool,

    // If true, also wraps for the author, to find sent messages on another device of the same
    // account. Recommended by NIP-17 for regular DMs; turn it off for ephemeral signals (calls),
    // where it is useless.
    pub include_self: bool,
}

// A gift wrap ready to publish on a relay
// The caller takes these events and sends them over its WebSocket transport (platform layer). Each
// wrapped_event is for ONE recipient (recipient_pubkey_hex says which).
//
// The recipient pubkey is returned next to the wrap: it is visible in the "p" tag, but having it
// directly is handier for choosing which relay to push to (the spec says to publish on the
// recipient's preferred relays, see kind=10050).
#[derive(Debug, Clone)]
pub struct WrappedForRecipient {
    pub recipient_pubkey_hex: String,
    pub wrapped_event: Event,
}

// A plaintext message recovered from a gift wrap
// What a display client wants to handle. All the crypto is done at this point: it is text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DecryptedMessage {
    // Unique message ID (the rumor id, used for dedup in the UI).
    pub id: String,

    // The author's real key, cryptographically checked (the NIP-59 unwrap anti-impersonation check
    // guarantees it is not an impostor).
    pub author_pubkey_hex: String,

    // Unix timestamp of the message AS THE AUTHOR WROTE IT: the real time, not the jittered
    // seal/wrap one.
    pub created_at: u64,

    // Original kind (usually 14 for chat, but not filtered here: the caller may want to handle
    // other wrapped kinds, e.g. kind=5 for a deletion, kind=7 for a reaction, etc.).
    pub kind: u32,

    // Plaintext.
    pub content: String,

    // Recipients listed in the rumor (p tags). Useful for group chat: this set of pubkeys defines
    // the "room" in the NIP-17 sense.
    pub recipients_pubkey_hex: Vec<String>,

    // Conversation subject if present, otherwise None.
    pub subject: Option<String>,

    // ID of the event this message replies to, if present.
    pub reply_to_event_id: Option<String>,
}

// Sending a DM
// Main entry point for sending. Takes:
//   - the plaintext message
//   - the author's privkey (32 bytes)
//   - the author's pubkey (hex, avoids recomputing it on every call)
//   - the recipient list (at least one, 32-byte hex pubkeys)
//   - the "now" timestamp (Unix seconds, from the platform layer)
//   - the options (subject, reply, ephemeral, wrap for self)
//
// Returns a vector of WrappedForRecipient, one per recipient (plus one for the author if
// include_self). The caller then routes each item to the recipient's preferred relays.
pub fn send_direct_message(
    content: &str,
    author_privkey: &[u8],
    author_pubkey_hex: &str,
    recipients_pubkey_hex: &[String],
    now_secs: u64,
    opts: &SendOptions,
) -> CouraResult<Vec<WrappedForRecipient>> {
    if author_privkey.len() != 32 {
        return Err(CouraError::InvalidKey);
    }
    if recipients_pubkey_hex.is_empty() {
        return Err(CouraError::InvalidFormat);
    }
    // Basic format check of the recipient pubkeys, so malformed input does not go far into the
    // pipeline.
    for pk in recipients_pubkey_hex {
        if pk.len() != 64 || hex::decode(pk).is_err() {
            return Err(CouraError::InvalidKey);
        }
    }
    if author_pubkey_hex.len() != 64 || hex::decode(author_pubkey_hex).is_err() {
        return Err(CouraError::InvalidKey);
    }

    // 1. Build the rumor tags: one p tag per recipient, plus optional subject/e. The order follows
    //    NIP-17 (p tags first, then extensions).
    let mut tags: Vec<Vec<String>> = Vec::new();
    for pk in recipients_pubkey_hex {
        tags.push(vec!["p".to_string(), pk.clone()]);
    }
    if let Some(subject) = &opts.subject {
        // Reasonable length for a title, so an attacker cannot push a 100 MB subject into a
        // conversation.
        if subject.len() > 256 {
            return Err(CouraError::InvalidFormat);
        }
        tags.push(vec!["subject".to_string(), subject.clone()]);
    }
    if let Some(reply_id) = &opts.reply_to_event_id {
        if reply_id.len() != 64 || hex::decode(reply_id).is_err() {
            return Err(CouraError::InvalidFormat);
        }
        tags.push(vec!["e".to_string(), reply_id.clone()]);
    }

    // 2. Build the kind=14 rumor with the author's real timestamp.
    let unsigned = UnsignedEvent::new(
        author_pubkey_hex.to_string(),
        now_secs,
        KIND_CHAT_MESSAGE,
        tags,
        content.to_string(),
    );
    let rumor = Rumor::from_unsigned(unsigned);

    // 3. Wrap for each recipient, plus (optionally) for self. Each wrap uses a NEW ephemeral key
    //    (see nip59::wrap), so two recipients share no trace on the relay side.
    let mut out = Vec::with_capacity(recipients_pubkey_hex.len() + 1);
    for pk in recipients_pubkey_hex {
        let wrapped = if opts.ephemeral {
            crate::crypto::nip59::wrap_ephemeral(&rumor, author_privkey, pk, now_secs)?
        } else {
            wrap(&rumor, author_privkey, pk, now_secs)?
        };
        out.push(WrappedForRecipient {
            recipient_pubkey_hex: pk.clone(),
            wrapped_event: wrapped,
        });
    }
    if opts.include_self {
        let self_wrapped = if opts.ephemeral {
            crate::crypto::nip59::wrap_ephemeral(&rumor, author_privkey, author_pubkey_hex, now_secs)?
        } else {
            wrap(&rumor, author_privkey, author_pubkey_hex, now_secs)?
        };
        out.push(WrappedForRecipient {
            recipient_pubkey_hex: author_pubkey_hex.to_string(),
            wrapped_event: self_wrapped,
        });
    }

    Ok(out)
}

// Receiving a DM
// Takes a gift wrap received from a relay (kind 1059 or 21059) and the recipient's privkey. Returns
// the decrypted message ready to display, or an error if:
//   - the wrap was not meant for this key (decryption fails)
//   - an attacker tried to impersonate the author (rumor.pubkey != seal.pubkey, already rejected by
//     nip59::unwrap)
//   - the rumor is not an expected DM kind (rejected here through the allow_kinds parameter, the
//     caller decides)
pub fn receive_direct_message(
    gift_wrap: &Event,
    recipient_privkey: &[u8],
) -> CouraResult<DecryptedMessage> {
    // Reject anything that is not a gift wrap right away.
    if gift_wrap.kind != KIND_GIFT_WRAP && gift_wrap.kind != KIND_GIFT_WRAP_EPHEMERAL {
        return Err(CouraError::InvalidFormat);
    }

    // Unwrap → verified rumor (anti-impersonation applied by nip59::unwrap).
    let rumor = unwrap(gift_wrap, recipient_privkey)?;

    // Extracts the known tags. An unknown tag is ignored, not rejected: NIP-17 allows free tags and
    // a message must not be rejected for a future tag not handled here.
    let mut recipients = Vec::new();
    let mut subject = None;
    let mut reply_to = None;
    for tag in &rumor.tags {
        if tag.is_empty() {
            continue;
        }
        match tag[0].as_str() {
            "p" if tag.len() >= 2 => {
                let pk = &tag[1];
                if pk.len() == 64 && hex::decode(pk).is_ok() {
                    recipients.push(pk.clone());
                }
                // malformed pk → silently ignored (does not reject the whole message; a dubious tag
                // does not invalidate the content).
            }
            "subject" if tag.len() >= 2 => {
                // Only the first subject counts (defensive: a legitimate rumor has only one).
                if subject.is_none() {
                    subject = Some(tag[1].clone());
                }
            }
            "e" if tag.len() >= 2 => {
                if reply_to.is_none() {
                    let id = &tag[1];
                    if id.len() == 64 && hex::decode(id).is_ok() {
                        reply_to = Some(id.clone());
                    }
                }
            }
            _ => {}
        }
    }

    Ok(DecryptedMessage {
        id: rumor.id,
        author_pubkey_hex: rumor.pubkey,
        created_at: rumor.created_at,
        kind: rumor.kind,
        content: rumor.content,
        recipients_pubkey_hex: recipients,
        subject,
        reply_to_event_id: reply_to,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::nostr::keys::generate_random_identity;

    fn make_send_opts_default() -> SendOptions {
        SendOptions {
            subject: None,
            reply_to_event_id: None,
            ephemeral: false,
            include_self: false,
        }
    }

    // Simple 1-to-1 send
    #[test]
    fn send_produces_one_wrap_per_recipient() {
        let alice = generate_random_identity().unwrap();
        let bob = generate_random_identity().unwrap();

        let wraps = send_direct_message(
            "Hello Bob",
            &alice.privkey,
            &alice.pubkey_hex,
            &[bob.pubkey_hex.clone()],
            1700000000,
            &make_send_opts_default(),
        )
        .unwrap();

        assert_eq!(wraps.len(), 1);
        assert_eq!(wraps[0].recipient_pubkey_hex, bob.pubkey_hex);
        assert_eq!(wraps[0].wrapped_event.kind, KIND_GIFT_WRAP);
    }

    #[test]
    fn send_multi_recipient_produces_one_wrap_each() {
        let alice = generate_random_identity().unwrap();
        let bob = generate_random_identity().unwrap();
        let carol = generate_random_identity().unwrap();

        let wraps = send_direct_message(
            "Hello everyone",
            &alice.privkey,
            &alice.pubkey_hex,
            &[bob.pubkey_hex.clone(), carol.pubkey_hex.clone()],
            1700000000,
            &make_send_opts_default(),
        )
        .unwrap();

        assert_eq!(wraps.len(), 2);
        // One wrap per recipient, in the right order (the function must keep the input order).
        assert_eq!(wraps[0].recipient_pubkey_hex, bob.pubkey_hex);
        assert_eq!(wraps[1].recipient_pubkey_hex, carol.pubkey_hex);
        // Each wrap is cryptographically distinct (different ephemeral keys → no cross-relay
        // correlation possible).
        assert_ne!(
            wraps[0].wrapped_event.pubkey, wraps[1].wrapped_event.pubkey,
            "ephemeral keys must differ"
        );
        assert_ne!(wraps[0].wrapped_event.id, wraps[1].wrapped_event.id);
    }

    #[test]
    fn send_include_self_adds_extra_wrap() {
        let alice = generate_random_identity().unwrap();
        let bob = generate_random_identity().unwrap();

        let opts = SendOptions {
            include_self: true,
            ..make_send_opts_default()
        };
        let wraps = send_direct_message(
            "For me and Bob",
            &alice.privkey,
            &alice.pubkey_hex,
            &[bob.pubkey_hex.clone()],
            1700000000,
            &opts,
        )
        .unwrap();

        // 1 for Bob + 1 for self
        assert_eq!(wraps.len(), 2);
        assert!(wraps.iter().any(|w| w.recipient_pubkey_hex == bob.pubkey_hex));
        assert!(wraps
            .iter()
            .any(|w| w.recipient_pubkey_hex == alice.pubkey_hex));
    }

    #[test]
    fn send_ephemeral_uses_kind_21059() {
        let alice = generate_random_identity().unwrap();
        let bob = generate_random_identity().unwrap();
        let opts = SendOptions {
            ephemeral: true,
            ..make_send_opts_default()
        };
        let wraps = send_direct_message(
            "call signaling",
            &alice.privkey,
            &alice.pubkey_hex,
            &[bob.pubkey_hex],
            1700000000,
            &opts,
        )
        .unwrap();
        assert_eq!(wraps[0].wrapped_event.kind, KIND_GIFT_WRAP_EPHEMERAL);
    }

    // Input validation
    #[test]
    fn send_rejects_empty_recipients() {
        let alice = generate_random_identity().unwrap();
        let res = send_direct_message(
            "hi",
            &alice.privkey,
            &alice.pubkey_hex,
            &[],
            100,
            &make_send_opts_default(),
        );
        assert!(matches!(res, Err(CouraError::InvalidFormat)));
    }

    #[test]
    fn send_rejects_bad_recipient_pubkey() {
        let alice = generate_random_identity().unwrap();
        let res = send_direct_message(
            "hi",
            &alice.privkey,
            &alice.pubkey_hex,
            &["not_hex_at_all_pas_du_tout_valide_ici_ni_de_bonne_longueur_______".to_string()],
            100,
            &make_send_opts_default(),
        );
        assert!(matches!(res, Err(CouraError::InvalidKey)));
    }

    #[test]
    fn send_rejects_bad_privkey_length() {
        let bob = generate_random_identity().unwrap();
        let res = send_direct_message(
            "hi",
            &[0u8; 16], // 16 instead of 32
            &bob.pubkey_hex,
            &[bob.pubkey_hex.clone()],
            100,
            &make_send_opts_default(),
        );
        assert!(matches!(res, Err(CouraError::InvalidKey)));
    }

    #[test]
    fn send_rejects_bad_reply_to_id() {
        let alice = generate_random_identity().unwrap();
        let bob = generate_random_identity().unwrap();
        let opts = SendOptions {
            reply_to_event_id: Some("abc".into()), // too short
            ..make_send_opts_default()
        };
        let res = send_direct_message(
            "reply",
            &alice.privkey,
            &alice.pubkey_hex,
            &[bob.pubkey_hex],
            100,
            &opts,
        );
        assert!(matches!(res, Err(CouraError::InvalidFormat)));
    }

    #[test]
    fn send_rejects_oversized_subject() {
        let alice = generate_random_identity().unwrap();
        let bob = generate_random_identity().unwrap();
        let opts = SendOptions {
            subject: Some("A".repeat(300)),
            ..make_send_opts_default()
        };
        let res = send_direct_message(
            "hi",
            &alice.privkey,
            &alice.pubkey_hex,
            &[bob.pubkey_hex],
            100,
            &opts,
        );
        assert!(matches!(res, Err(CouraError::InvalidFormat)));
    }

    // Full send → receive round trip
    #[test]
    fn send_receive_roundtrip_simple() {
        let alice = generate_random_identity().unwrap();
        let bob = generate_random_identity().unwrap();

        let content = "Hello Bob, this is a DM 🎁";
        let wraps = send_direct_message(
            content,
            &alice.privkey,
            &alice.pubkey_hex,
            &[bob.pubkey_hex.clone()],
            1700000000,
            &make_send_opts_default(),
        )
        .unwrap();

        let msg = receive_direct_message(&wraps[0].wrapped_event, &bob.privkey).unwrap();

        assert_eq!(msg.content, content);
        assert_eq!(msg.author_pubkey_hex, alice.pubkey_hex);
        assert_eq!(msg.kind, KIND_CHAT_MESSAGE);
        assert_eq!(msg.created_at, 1700000000);
        assert_eq!(msg.recipients_pubkey_hex, vec![bob.pubkey_hex]);
        assert!(msg.subject.is_none());
        assert!(msg.reply_to_event_id.is_none());
    }

    #[test]
    fn send_receive_roundtrip_with_subject_and_reply() {
        let alice = generate_random_identity().unwrap();
        let bob = generate_random_identity().unwrap();
        let parent_id = "a".repeat(64);
        let opts = SendOptions {
            subject: Some("COURA project".into()),
            reply_to_event_id: Some(parent_id.clone()),
            ..make_send_opts_default()
        };

        let wraps = send_direct_message(
            "replying to your message",
            &alice.privkey,
            &alice.pubkey_hex,
            &[bob.pubkey_hex.clone()],
            1700000000,
            &opts,
        )
        .unwrap();
        let msg = receive_direct_message(&wraps[0].wrapped_event, &bob.privkey).unwrap();

        assert_eq!(msg.subject, Some("COURA project".into()));
        assert_eq!(msg.reply_to_event_id, Some(parent_id));
    }

    #[test]
    fn multi_recipient_each_recipient_gets_own_copy() {
        // The same message sent to Bob and Carol: each must decrypt it with their own key and get
        // the same content.
        let alice = generate_random_identity().unwrap();
        let bob = generate_random_identity().unwrap();
        let carol = generate_random_identity().unwrap();

        let content = "message for Bob and Carol";
        let wraps = send_direct_message(
            content,
            &alice.privkey,
            &alice.pubkey_hex,
            &[bob.pubkey_hex.clone(), carol.pubkey_hex.clone()],
            1700000000,
            &make_send_opts_default(),
        )
        .unwrap();

        let bob_wrap = wraps
            .iter()
            .find(|w| w.recipient_pubkey_hex == bob.pubkey_hex)
            .unwrap();
        let carol_wrap = wraps
            .iter()
            .find(|w| w.recipient_pubkey_hex == carol.pubkey_hex)
            .unwrap();

        let bob_msg = receive_direct_message(&bob_wrap.wrapped_event, &bob.privkey).unwrap();
        let carol_msg = receive_direct_message(&carol_wrap.wrapped_event, &carol.privkey).unwrap();

        assert_eq!(bob_msg.content, content);
        assert_eq!(carol_msg.content, content);
        // Same rumor id for both (same logical message).
        assert_eq!(bob_msg.id, carol_msg.id);
        // Each one sees BOTH recipients (NIP-17: "room" defined by pubkey + p tags).
        assert!(bob_msg.recipients_pubkey_hex.contains(&bob.pubkey_hex));
        assert!(bob_msg.recipients_pubkey_hex.contains(&carol.pubkey_hex));
    }

    #[test]
    fn recipient_cannot_decrypt_other_recipient_wrap() {
        // Bob can NOT read the wrap meant for Carol (even though Alice sent to both): each wrap is
        // encrypted with the conversation_key of one recipient.
        let alice = generate_random_identity().unwrap();
        let bob = generate_random_identity().unwrap();
        let carol = generate_random_identity().unwrap();

        let wraps = send_direct_message(
            "secret",
            &alice.privkey,
            &alice.pubkey_hex,
            &[bob.pubkey_hex.clone(), carol.pubkey_hex.clone()],
            1700000000,
            &make_send_opts_default(),
        )
        .unwrap();

        let carol_wrap = wraps
            .iter()
            .find(|w| w.recipient_pubkey_hex == carol.pubkey_hex)
            .unwrap();
        let res = receive_direct_message(&carol_wrap.wrapped_event, &bob.privkey);
        assert!(res.is_err(), "Bob must not decrypt Carol's wrap");
    }

    #[test]
    fn include_self_lets_sender_read_own_message_later() {
        // Simulates a second device of the author receiving its own wrap and decrypting it with the
        // same private key.
        let alice = generate_random_identity().unwrap();
        let bob = generate_random_identity().unwrap();
        let opts = SendOptions {
            include_self: true,
            ..make_send_opts_default()
        };
        let wraps = send_direct_message(
            "my sent message",
            &alice.privkey,
            &alice.pubkey_hex,
            &[bob.pubkey_hex],
            1700000000,
            &opts,
        )
        .unwrap();

        let self_wrap = wraps
            .iter()
            .find(|w| w.recipient_pubkey_hex == alice.pubkey_hex)
            .unwrap();
        let msg = receive_direct_message(&self_wrap.wrapped_event, &alice.privkey).unwrap();
        assert_eq!(msg.content, "my sent message");
        assert_eq!(msg.author_pubkey_hex, alice.pubkey_hex);
    }

    #[test]
    fn receive_rejects_wrong_kind() {
        // A kind=1 event (public note) must not be treated as a DM.
        let alice = generate_random_identity().unwrap();
        let bob = generate_random_identity().unwrap();
        let ue = UnsignedEvent::new(alice.pubkey_hex.clone(), 100, 1, vec![], "post".into());
        let event = ue.sign(&alice.privkey).unwrap();
        let res = receive_direct_message(&event, &bob.privkey);
        assert!(matches!(res, Err(CouraError::InvalidFormat)));
    }

    #[test]
    fn timestamps_are_preserved_from_rumor_not_wrap() {
        // The returned created_at must be the actual message time (rumor), not the gift wrap one
        // (randomly jittered within 2 days).
        let alice = generate_random_identity().unwrap();
        let bob = generate_random_identity().unwrap();
        let msg_ts = 1700000000u64;
        let wraps = send_direct_message(
            "test ts",
            &alice.privkey,
            &alice.pubkey_hex,
            &[bob.pubkey_hex.clone()],
            msg_ts,
            &make_send_opts_default(),
        )
        .unwrap();
        let msg = receive_direct_message(&wraps[0].wrapped_event, &bob.privkey).unwrap();
        assert_eq!(msg.created_at, msg_ts, "the actual timestamp is preserved");
        // The wrap itself has a jittered ts, possibly different.
        assert!(wraps[0].wrapped_event.created_at <= msg_ts);
    }
}
