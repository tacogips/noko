//! Local workflow execution composition.
mod agent_resume;
pub(crate) mod build;
pub(crate) mod container;
mod entry;
pub(crate) mod external_callee;
pub(crate) mod frames;
pub(crate) mod git_grant;
pub(crate) mod host;
pub(crate) mod host_overrides;
mod image_build;
pub(crate) mod owner;
pub(crate) mod provider;
pub(crate) mod request;
pub(crate) mod resolve;
pub(crate) mod scenario;
mod single_step;
mod standalone_policy;
mod variant;

#[cfg(test)]
mod tests;
