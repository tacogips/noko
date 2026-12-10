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

/// Construct the standard resolver transport without redirect following.
#[must_use]
pub fn refuse_redirects_client() -> noko_httpx::HttpxClient {
    noko_httpx::HttpxClient::new(noko_httpx::ClientOptions {
        redirect: noko_httpx::RedirectPolicy::RefuseRedirects,
        timeout: Some(std::time::Duration::from_secs(30)),
        ..noko_httpx::ClientOptions::default()
    })
}
