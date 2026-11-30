//! Offline admission policy for public HTTPS destinations.

pub mod address;
pub mod url;

pub mod dns;

/// Guarded HTTPS fetching and redirect handling.
pub mod transport;

/// Offline feed and document parsing.
pub mod parser;

/// Fixed-origin public web discovery.
pub mod discovery;

/// Offline browser bridge and guarded route mediation.
pub mod browser;

/// HTTP-first public web document reader.
pub mod reader;

#[cfg(test)]
mod browser_tests;
