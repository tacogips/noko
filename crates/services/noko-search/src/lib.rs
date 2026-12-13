#![forbid(unsafe_code)]
//! Embedded, authorization-aware search for tasks and knowledge.
pub mod adapters;
pub mod analyzer;
mod candidates;
pub mod error;
mod generation;
pub mod indexer;
mod memory;
pub mod pagerank;
mod reindex;
pub mod relevance;
pub mod retrieve;
pub mod schema;
mod status;
mod watermark;
pub use error::{Result, SearchError};
pub use indexer::{
    IndexReport, OpenState, RebuildReason, ReindexOptions, SearchDocument, SearchIndex,
    SearchSources, TaskChange, TaskChangeFeed,
};
pub use status::SearchStatus;

use noko_sqlitex as _;
use serde as _;
use serde_json as _;

#[cfg(test)]
include!("indexer_tests.rs");
