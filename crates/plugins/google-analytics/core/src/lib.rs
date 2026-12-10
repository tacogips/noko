#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks;

pub mod errors;
pub mod failure;
pub mod preflight;
pub mod profiles;
pub mod resources;
pub mod scopes;
pub mod secret;
pub mod service;
pub mod tiers;
