//! Definition editing primitives and storage ports.
pub mod document;
pub mod drift;
pub mod patch;
pub use document::{Document, DocumentError, Runtime};
pub mod service;
