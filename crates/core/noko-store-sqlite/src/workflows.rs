//! Generation-15 SQLite compact-JSON workflow catalog.
#![forbid(unsafe_code)]

pub mod admission;
pub mod claims;
pub mod ephemeral;
pub mod history_bridge;
pub mod model;
mod schema;
pub mod sync;
mod sync_reconcile;
pub mod types;

#[cfg(test)]
mod tests;

pub(crate) use schema::SCHEMA;

pub use admission::{admit_workflow, is_compact_json, is_hex64, valid_workflow_id};
pub use claims::{
    delete_user_workflow, import_user_workflows_atomic, list_visible_workflows,
    lookup_visible_workflow, read_catalog_authority, read_workflow_assets, register_user_workflow,
    set_workflow_active, update_user_workflow,
};
pub use ephemeral::{
    EPHEMERAL_SCHEMA, clear_ephemeral_workflows, ensure_ephemeral_tables,
    lookup_with_ephemeral_overlay, populate_ephemeral_workflows,
    read_assets_with_ephemeral_overlay,
};
pub use sync::{
    cleanup_orphaned_claims_for_store, cleanup_single_orphaned_claim, compute_intent_digest,
    preflight_claim_and_stage_batch, preflight_claim_and_stage_multi_package_batch,
    read_package_sync_state, reconcile_verified_store_sync, replay_staged_sync_batch,
    rollback_staged_sync_batch, verify_recovery_authority_non_mutating,
};
pub use types::{
    AdmittedWorkflow, AssetKind, AuthorityMismatchDetails, CallerVisibility, PackageOwner,
    PackageScope, PackageSyncOperation, PackageSyncState, PreparedSyncBatch, ReconcileSyncSummary,
    RecoveryAuthorityBinding, StagedSyncBatch, StagedSyncWorkflow, WorkflowAsset,
    WorkflowCatalogError, WorkflowClaim, WorkflowListFilter, WorkflowOwner, WorkflowRecord,
    WorkflowSourceKind,
};
