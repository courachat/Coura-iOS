// bincode deserialization with a bounded allocation size.
//
// bincode allocates according to the lengths prefixed in the blob. A hostile blob declaring a Vec
// of length u64::MAX triggers a huge allocation attempt → OOM → process crash.
//
// Blobs from local storage (Signal sessions, sender keys) are not a hostile source: their integrity
// is that of the encrypted storage (SQLCipher). But some paths receive bincode from a possibly
// malicious peer:
//   - SenderKeyDistribution parsed from the Double Ratchet channel (a group member could send a
//     tampered blob)
//   - SenderMessage decoded from the group transport
//
// This helper caps the allocation at a reasonable limit. Beyond it, deserialization fails cleanly
// instead of attempting the allocation.
//
// The limit is generous compared to the expected structures (a Signal session is a few hundred
// bytes, a SenderKeyDistribution ~100 bytes) but low enough that no legitimate blob comes close.

use crate::error::{CouraError, CouraResult};
use bincode::Options;
use serde::de::DeserializeOwned;

// 1 MB: far above any legitimate core structure, far below an OOM risk. A session or distribution
// blob larger than this is necessarily malformed or hostile.
pub const MAX_DESERIALIZE_BYTES: u64 = 1024 * 1024;

// Deserializes a bincode blob with the default allocation limit. Use it for anything coming from a
// source not fully under control (transport, DR channel, data between members).
pub fn deserialize_bounded<T: DeserializeOwned>(bytes: &[u8]) -> CouraResult<T> {
    deserialize_with_limit(bytes, MAX_DESERIALIZE_BYTES)
}

// Variant with an explicit limit, for structures with a tighter natural bound.
pub fn deserialize_with_limit<T: DeserializeOwned>(
    bytes: &[u8],
    limit: u64,
) -> CouraResult<T> {
    // Same wire format as bincode::serialize/deserialize (fixint, trailing bytes allowed), so blobs
    // written by the unbounded helpers decode identically here.
    bincode::DefaultOptions::new()
        .with_fixint_encoding()
        .allow_trailing_bytes()
        .with_limit(limit)
        .deserialize(bytes)
        .map_err(|e| CouraError::Internal(format!("bincode deserialize: {e}")))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde::{Deserialize, Serialize};

    #[derive(Serialize, Deserialize, PartialEq, Debug)]
    struct Sample {
        id: u32,
        payload: Vec<u8>,
    }

    #[test]
    fn roundtrip_within_limit() {
        let s = Sample {
            id: 42,
            payload: vec![1, 2, 3, 4],
        };
        let bytes = bincode::serialize(&s).unwrap();
        let restored: Sample = deserialize_bounded(&bytes).unwrap();
        assert_eq!(restored, s);
    }

    #[test]
    fn oversized_length_prefix_is_rejected_not_ooming() {
        // A blob declaring a huge Vec<u8> length. Without a limit, bincode would try to allocate
        // gigabytes; with the limit, it refuses cleanly.
        //
        // bincode format of a Sample: id (u32 LE = 4 bytes), then the Vec length (u64 LE = 8
        // bytes), then the bytes.
        let mut malicious = Vec::new();
        malicious.extend_from_slice(&7u32.to_le_bytes()); // id = 7
        malicious.extend_from_slice(&u64::MAX.to_le_bytes()); // len = huge
        // no payload behind it: the blob lies about its size

        let result: CouraResult<Sample> = deserialize_bounded(&malicious);
        assert!(result.is_err(), "an oversized blob must be rejected");
    }

    #[test]
    fn limit_blocks_oversized_allocation_claim() {
        // The protection that matters: a blob CLAIMING to hold a gigantic Vec is rejected before
        // the allocation, whatever the actual blob size. That is the OOM vector.
        let mut malicious = Vec::new();
        malicious.extend_from_slice(&1u32.to_le_bytes()); // id
        malicious.extend_from_slice(&(10 * 1024 * 1024u64).to_le_bytes()); // 10 MB announced
        malicious.push(0); // a single byte of actual payload

        // 1 MB limit → refuses to allocate the 10 MB announced
        let result: CouraResult<Sample> = deserialize_with_limit(&malicious, MAX_DESERIALIZE_BYTES);
        assert!(
            result.is_err(),
            "a Vec announced at 10 MB must be refused under a 1 MB limit"
        );
    }
}
