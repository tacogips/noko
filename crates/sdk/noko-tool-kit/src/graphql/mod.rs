//! Bounded catalog-driven GraphQL subset.

pub mod ast;
pub mod coerce;
pub mod lexer;
pub mod parser;
pub mod projection;
pub mod runtime;
pub mod validator;

use crate::error::ResourceLimitKind;
pub use runtime::{Resolver, ResolverFuture, ResolverMap, Runtime};

pub const LIMIT_DOCUMENT_BYTES: usize = 262_144;
pub const LIMIT_TOKENS: usize = 20_000;
pub const LIMIT_DEPTH: usize = 32;
pub const LIMIT_SELECTIONS: usize = 1_000;
pub const LIMIT_ROOT_FIELDS: usize = 64;
pub const LIMIT_CONTAINER_ENTRIES: usize = 1_000;
pub const LIMIT_INPUT_VALUE_NODES: usize = 10_000;
pub const LIMIT_RESOLVER_RESULT_NODES: usize = 10_000;
pub const LIMIT_CONCURRENT_QUERY_RESOLVERS: usize = 8;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GraphqlError {
    pub code: &'static str,
    pub message: String,
    pub limit: Option<ResourceLimitKind>,
}
impl GraphqlError {
    #[must_use]
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            limit: None,
        }
    }
    #[must_use]
    pub fn syntax(message: impl Into<String>) -> Self {
        Self::new("SYNTAX", message)
    }
    #[must_use]
    pub fn resource(kind: ResourceLimitKind) -> Self {
        Self {
            code: "RESOURCE_LIMIT",
            message: format!("resource limit exceeded: maximum {}", kind.max_value()),
            limit: Some(kind),
        }
    }
}
