//! Content-defined chunks used by schema-2 workflow history objects.

use ring::digest::{SHA256, digest};
use serde::{Deserialize, Serialize};
use std::fmt::Write;

/// The on-disk identifier for the Riela-compatible chunk format.
pub const FORMAT: &str = "sha256-chunks-v1";
const MIN: usize = 2048;
const MAX: usize = 16384;

/// An ordered list of content hashes for one file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ChunkList {
    pub format: String,
    pub byte_count: usize,
    pub chunks: Vec<String>,
}

/// Invalid or corrupt chunk content.
#[derive(Debug, thiserror::Error)]
#[error("invalid or corrupt history chunk")]
pub struct ChunkError;

fn gear(byte: u8) -> u64 {
    let mut x = u64::from(byte).wrapping_add(0x9e3779b97f4a7c15);
    x = (x ^ (x >> 30)).wrapping_mul(0xbf58476d1ce4e5b9);
    x = (x ^ (x >> 27)).wrapping_mul(0x94d049bb133111eb);
    x ^ (x >> 31)
}

/// Split the input at the reference Gear boundaries, without an empty final chunk.
#[must_use]
pub fn split(bytes: &[u8]) -> Vec<&[u8]> {
    let mut result = Vec::new();
    let mut start = 0;
    let mut rolling = 0u64;
    for (index, byte) in bytes.iter().copied().enumerate() {
        rolling = rolling.wrapping_shl(1).wrapping_add(gear(byte));
        let length = index + 1 - start;
        if length >= MIN && (rolling & 0x1fff == 0 || length == MAX) {
            result.push(&bytes[start..=index]);
            start = index + 1;
            rolling = 0;
        }
    }
    if start < bytes.len() {
        result.push(&bytes[start..]);
    }
    result
}

/// Compute a lowercase SHA-256 content identifier.
#[must_use]
pub fn sha256(bytes: &[u8]) -> String {
    let mut result = String::with_capacity(64);
    for byte in digest(&SHA256, bytes).as_ref() {
        let _ = write!(result, "{byte:02x}");
    }
    result
}

/// Construct a chunk list; the caller must publish each returned chunk immutably.
#[must_use]
pub fn encode(bytes: &[u8]) -> (ChunkList, Vec<&[u8]>) {
    let chunks = split(bytes);
    let list = ChunkList {
        format: FORMAT.to_owned(),
        byte_count: bytes.len(),
        chunks: chunks.iter().map(|chunk| sha256(chunk)).collect(),
    };
    (list, chunks)
}

/// Reconstruct and verify both each chunk and the complete object.
pub fn decode<F>(
    list: &ChunkList,
    expected_digest: &str,
    mut read: F,
) -> Result<Vec<u8>, ChunkError>
where
    F: FnMut(&str) -> Result<Vec<u8>, ChunkError>,
{
    if list.format != FORMAT || list.chunks.len() > list.byte_count / MIN + 1 {
        return Err(ChunkError);
    }
    let mut result = Vec::new();
    for (index, hash) in list.chunks.iter().enumerate() {
        if hash.len() != 64
            || !hash
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err(ChunkError);
        }
        let chunk = read(hash)?;
        if chunk.is_empty()
            || chunk.len() > MAX
            || (index + 1 != list.chunks.len() && chunk.len() < MIN)
            || chunk.len() > list.byte_count.saturating_sub(result.len())
            || sha256(&chunk) != *hash
        {
            return Err(ChunkError);
        }
        result.extend_from_slice(&chunk);
    }
    if result.len() != list.byte_count || sha256(&result) != expected_digest {
        return Err(ChunkError);
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::{gear, sha256};

    #[test]
    fn gear_table_matches_pinned_reference() {
        assert_eq!(gear(0), 0xe220_a839_7b1d_cdaf);
        assert_eq!(gear(1), 0x910a_2dec_8902_5cc1);
        assert_eq!(gear(255), 0x338c_5071_4628_3fb4);
        let table: Vec<u8> = (0..=u8::MAX)
            .flat_map(|index| gear(index).to_be_bytes())
            .collect();
        assert_eq!(
            sha256(&table),
            "ca301dd7f08f4ec4fd71001e0de91ea3c29abd83ac647af537172f0a7485b0e5"
        );
    }
}
