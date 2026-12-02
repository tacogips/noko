//! Embedded, authorization-aware search for tasks and knowledge.
pub mod adapters;
pub mod analyzer;
mod candidates;
pub mod error;
pub mod indexer;
pub mod pagerank;
pub mod relevance;
pub mod retrieve;
pub mod schema;
mod watermark;
pub use error::{Result, SearchError};
pub use indexer::{SearchDocument, SearchIndex, TaskChange, TaskChangeFeed};

use noko_sqlitex as _;
use serde as _;
use serde_json as _;

#[cfg(test)]
include!("indexer_tests.rs");
