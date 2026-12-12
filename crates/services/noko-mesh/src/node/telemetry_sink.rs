//! Validated persistence of Sub telemetry snapshots on a Main node.
use std::{
    io,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, PoisonError},
};

use crate::{rpc::NodeRole, rpc::NodeTelemetry, telemetry::TelemetryCache};

/// Shared handle to one lazily opened [`TelemetryCache`] per Main node.
///
/// The cache is opened and migrated on first use and retried on the next call
/// when opening fails. The lock is only held inside synchronous code, never
/// across an `.await`.
#[derive(Clone)]
pub(super) struct TelemetrySink {
    root: PathBuf,
    cache: Arc<Mutex<Option<TelemetryCache>>>,
}

impl TelemetrySink {
    pub(super) fn new(root: &Path) -> Self {
        Self {
            root: root.to_owned(),
            cache: Arc::new(Mutex::new(None)),
        }
    }

    /// Parse and check a snapshot against the authenticated peer identity,
    /// persist it, and return the parsed snapshot.
    pub(super) fn record(
        &self,
        env: &str,
        epoch: u64,
        value: &serde_json::Value,
    ) -> io::Result<NodeTelemetry> {
        let snapshot: NodeTelemetry =
            serde_json::from_value(value.clone()).map_err(io::Error::other)?;
        if snapshot.node_id != env || snapshot.epoch != epoch || snapshot.role != NodeRole::Sub {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "telemetry identity mismatch",
            ));
        }
        let mut slot = self.cache.lock().unwrap_or_else(PoisonError::into_inner);
        if slot.is_none() {
            let db = crate::db::open(
                &self.root.join("mesh/mesh.sqlite"),
                &noko_clock::SystemClock,
            )
            .map_err(io::Error::other)?;
            *slot = Some(TelemetryCache::new(db).map_err(io::Error::other)?);
        }
        let Some(cache) = slot.as_ref() else {
            return Err(io::Error::other("telemetry cache unavailable"));
        };
        if let Err(error) = cache.put(env, &snapshot, crate::util::now_ms()) {
            // Drop the cached connection so the next call reopens, as a
            // per-notification open would.
            *slot = None;
            return Err(io::Error::other(error));
        }
        Ok(snapshot)
    }
}
