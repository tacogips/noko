//! Replay Riela content-addressed history chunks.
use noko_registry::wfhistory::chunks::{self, ChunkError, ChunkList};

/// Verify each chunk and the complete reconstructed content.
pub fn replay_chunks<F>(list: &ChunkList, digest: &str, read: F) -> Result<Vec<u8>, ChunkError>
where
    F: FnMut(&str) -> Result<Vec<u8>, ChunkError>,
{
    chunks::decode(list, digest, read)
}
