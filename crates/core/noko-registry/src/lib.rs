//! Workflow and plugin registry.
#![forbid(unsafe_code)]

pub mod activation;
pub mod bundle;
pub mod catalog;
pub mod catalog_owner;
pub mod compact;
pub mod coordinator;
pub mod definition;
pub mod gqlprovider;
pub mod mutable;
pub mod package_view;
pub mod reglock;
pub mod routine;
pub mod service;
pub mod wfhistory;

pub use package_view::{
    IntegrityStatus, PackageKind, PackageManifestView, PluginActionBinding, WorkflowEntry,
};
