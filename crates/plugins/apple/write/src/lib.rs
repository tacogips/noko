#![forbid(unsafe_code)]
//! Full Apple resolver registry.

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

mod mutations;

use noko_plugin_apple_core::{AppleError, AppleRole, ErrorCode};
use noko_plugin_apple_gql::{OperationKind, ResolverRegistry};
use noko_plugin_apple_permissions::PermissionProgress;
use noko_plugin_apple_read::{AppleDeps, ReaderRegistry};
use noko_plugin_apple_schema::AppleSchema;
use serde_json::{Map, Value};
use std::sync::Arc;

/// Receives progress events emitted during permission requests.
pub type ProgressSink = Arc<dyn Fn(PermissionProgress) + Send + Sync>;

/// Adds mutations to the reader's query resolvers.
pub struct FullRegistry {
    reader: ReaderRegistry,
    progress: ProgressSink,
}

impl FullRegistry {
    /// Construct a registry with a no-op progress sink.
    pub fn new(deps: AppleDeps) -> Result<Self, AppleError> {
        Self::with_progress_sink(deps, Arc::new(|_| {}))
    }

    /// Construct a registry with an injected permission progress sink.
    pub fn with_progress_sink(deps: AppleDeps, progress: ProgressSink) -> Result<Self, AppleError> {
        Ok(Self {
            reader: ReaderRegistry::new(deps)?,
            progress,
        })
    }
}

impl ResolverRegistry for FullRegistry {
    fn contains(&self, kind: OperationKind, field: &str) -> bool {
        match kind {
            OperationKind::Query => self.reader.contains(kind, field),
            OperationKind::Mutation => AppleSchema::for_role(AppleRole::Full)
                .entries()
                .iter()
                .any(|entry| entry.kind == kind && entry.name == field),
            OperationKind::Command => false,
        }
    }

    fn resolve(
        &self,
        kind: OperationKind,
        field: &str,
        args: Map<String, Value>,
    ) -> Result<Value, AppleError> {
        match kind {
            OperationKind::Query => self.reader.resolve(kind, field, args),
            OperationKind::Mutation if self.contains(kind, field) => self.mutate(field, &args),
            OperationKind::Mutation | OperationKind::Command => {
                Err(AppleError::coded(ErrorCode::NotFound, "Unknown mutation"))
            }
        }
    }
}
