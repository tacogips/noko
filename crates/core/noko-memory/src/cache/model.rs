//! Cache operation input and output types.

use serde::{Deserialize, Serialize};

use super::CacheStats;

/// One value to insert. Times use milliseconds since the Unix epoch.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CachePut {
    pub key: String,
    pub fetched_at: String,
    pub payload: serde_json::Value,
    #[serde(default)]
    pub protect_from_eviction: bool,
}
/// A revision-checked cache key.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct CacheReference {
    pub key: String,
    pub revision: String,
}
/// A revision-checked protection update.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CacheProtection {
    pub key: String,
    pub revision: String,
    pub protect_from_eviction: bool,
}
/// Cache entry metadata and optionally its payload.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CacheEntry {
    pub key: String,
    pub scope: String,
    pub revision: String,
    pub fetched_at: String,
    pub expires_at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub payload: Option<serde_json::Value>,
    pub byte_count: i64,
    pub protect_from_eviction: bool,
}
/// Per-key operation outcome.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CacheLookup {
    pub key: String,
    pub status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub entry: Option<CacheEntry>,
}
/// Atomic operation result.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CacheResult {
    pub results: Vec<CacheLookup>,
    pub deleted_count: usize,
    pub stats: CacheStats,
}
/// Outcome of bounded maintenance over explicitly selected caches.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CacheMaintenanceResult {
    pub status: String,
    pub cache_count: usize,
    pub failed_cache_count: usize,
    pub failed_cache_ids: Vec<String>,
    pub deferred_cache_count: usize,
    pub skipped_cache_count: usize,
    pub entry_count: i64,
    pub byte_count: i64,
    pub protected_byte_count: i64,
    pub expired_entry_count: usize,
    pub evicted_entry_count: usize,
}
