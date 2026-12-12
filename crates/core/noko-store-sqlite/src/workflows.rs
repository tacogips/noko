//! SQLite workflow catalog.
#![forbid(unsafe_code)]

pub mod admission;
mod schema;

pub(crate) use schema::SCHEMA;
