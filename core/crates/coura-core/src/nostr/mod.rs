// Nostr module: keys, events, messages, relays.
//
// Submodules (in dependency order):
//   - keys    : key management (derivation, BASE32 alias, ID, Schnorr)
//   - event   : NIP-01 construction and serialization
//   - message : full NIP-17 private DM pipeline (wrap + unwrap)
//   - relay   : discovery (NIP-65), DM relays (NIP-17 10050), signed bootstrap

pub mod event;
pub mod keys;
pub mod message;
pub mod relay;

pub use event::{Event, UnsignedEvent};
pub use keys::{
    derive_identity_from_recovery_code, generate_coura_id, generate_random_identity,
    generate_recovery_code, sign_schnorr, verify_schnorr, DerivedIdentity,
};
pub use message::{
    receive_direct_message, send_direct_message, DecryptedMessage, SendOptions,
    WrappedForRecipient, KIND_CHAT_MESSAGE,
};
pub use relay::{
    build_nip17_dm_relays, build_nip65_relay_list, is_valid_relay_url, parse_nip17_dm_relays,
    parse_nip65_relay_list, verify_bootstrap_from_trusted, RelayInfo, RelayMarker,
    KIND_DM_RELAYS, KIND_RELAY_LIST_METADATA,
};
