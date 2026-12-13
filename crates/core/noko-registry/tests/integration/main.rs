#![forbid(unsafe_code)]

mod activation;
mod bundle_inheritance;
mod bundle_loader;
#[cfg(unix)]
mod bundle_node_file;
mod bundle_resolved;
#[cfg(unix)]
mod callee_order;
mod catalog;
mod catalog_owner;
#[cfg(unix)]
mod catalog_resolved;
mod compact;
mod compact_configured;
#[cfg(unix)]
mod compact_origin_tie;
mod configured_catalog;
mod consolidation;
#[cfg(unix)]
mod consolidation_delete;
#[cfg(unix)]
mod consolidation_package;
#[cfg(unix)]
mod consolidation_runtime;
#[cfg(unix)]
mod deactivation_shadow;
mod definition_document;
mod definition_edits;
mod definition_lifecycle;
mod gqlprovider;
#[cfg(unix)]
mod gqlprovider_operations;
#[cfg(unix)]
mod gqlprovider_public;
mod history_bundle;
mod history_chunks;
mod history_identity;
mod history_inventory;
mod history_operations;
mod history_paging;
mod history_root;
mod history_root_selection;
mod history_shared_nodes;
mod history_swift_golden;
mod mutable;
#[cfg(unix)]
mod mutable_delete;
#[cfg(unix)]
mod mutable_execution;
#[cfg(unix)]
mod mutable_registration;
#[cfg(unix)]
mod mutable_replace;
#[cfg(unix)]
mod mutable_retirement;
#[cfg(unix)]
mod pinned_registry_update;
#[cfg(unix)]
mod registry_service;
mod riela_extends;
mod riela_extends_equivalence;
mod routine_overlap;
mod routine_service;
#[cfg(unix)]
mod shared_materialization;
