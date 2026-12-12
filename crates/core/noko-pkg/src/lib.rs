//! Phase 5 pkg crate.
#![forbid(unsafe_code)]

pub mod archive;
pub mod error;
pub mod github;
mod hex;
pub mod index;
pub mod install_plan;
pub mod installed;
pub use package_store::{
    DbSyncIntent, DbSyncOperation, DbSyncPrepareContext, PackageDbSyncHook, PreparedSyncPackage,
};
pub mod integrity;
pub mod legacy_md5;
pub mod lockfile;
pub mod loop_readiness;
pub mod manifest;
pub mod materialize;
#[cfg(unix)]
pub mod package_store;
pub mod plugin_catalog;
pub mod plugin_manifest;
pub mod plugin_release;
pub mod pluginverify;
pub mod publish;
pub mod registries;
pub mod release_sign;
pub mod runner;
pub mod scanner;
pub mod search;
pub mod skills;
pub mod store_lock;
pub mod trust_root;

#[cfg(unix)]
mod checked_file;
#[cfg(unix)]
mod pkgtxn;
#[cfg(unix)]
mod pkgtxn_recover;
#[cfg(unix)]
mod store_txn;
#[cfg(unix)]
mod txn_journal_io;
#[cfg(unix)]
mod txn_retirement;
#[cfg(unix)]
mod txn_skill_paths;
#[cfg(unix)]
mod txn_skill_stage;
#[cfg(unix)]
mod txn_target_digest;
#[cfg(unix)]
mod txn_target_io;
#[cfg(unix)]
mod txn_target_layout;
