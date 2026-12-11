#![forbid(unsafe_code)]

/// Configuration path selection and private file operations.
pub mod config;
pub mod llm_config;

/// Common output, URL and schema helpers.
pub mod model;
/// Guarded loopback proxy for explicitly isolated browser processes.
pub mod proxy;
/// Public-network address and backend policy.
pub mod ssrf;

/// Guarded single-request HTTP transport.
pub mod transport;
