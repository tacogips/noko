#![forbid(unsafe_code)]

#[cfg(unix)]
#[path = "../support/catalog_fixture.rs"]
pub(crate) mod catalog_fixture;

#[cfg(unix)]
mod api_keys;
mod assets;
#[cfg(unix)]
mod builtin_host;
#[cfg(unix)]
mod catalog_builtin_cache;
#[cfg(unix)]
mod catalog_builtin_data;
#[cfg(unix)]
mod catalog_builtin_fixture_smoke;
#[cfg(unix)]
mod catalog_builtin_signals;
#[cfg(unix)]
mod catalog_builtin_state;
mod catalog_claimed_launch;
#[cfg(unix)]
mod configuration;
mod console;
mod csrf;
mod listener;
#[cfg(unix)]
mod listener_unix;
#[cfg(unix)]
mod media_durability;
mod native_keys;
mod overview;
#[cfg(unix)]
mod p11_openrouter_decisions_workflow;
mod p7_sdk_grants;
#[cfg(unix)]
mod p7_typesafe_workflow;
#[cfg(unix)]
mod passkey_http;
#[cfg(unix)]
mod passkey_users;
#[cfg(unix)]
mod passkeys;
#[cfg(unix)]
mod phase6_domains_http;
#[cfg(unix)]
mod production_principals;
#[cfg(unix)]
mod routine_http;
#[cfg(unix)]
mod work_interrupted_branch;
