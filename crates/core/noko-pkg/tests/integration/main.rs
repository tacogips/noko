#![forbid(unsafe_code)]

#[cfg(unix)]
mod archive_contract;

#[cfg(unix)]
mod archive_package;

#[cfg(unix)]
mod git_cancellation_contract;

mod github_contract;

mod install_plan_contract;

#[cfg(unix)]
mod installed_integrity;

#[cfg(unix)]
mod integrity_contract;

mod lockfile_contract;

mod loop_readiness_contract;

#[cfg(unix)]
mod manifest_contract;

#[cfg(unix)]
mod materialize_contract;

#[cfg(unix)]
mod package_store_contract;

#[cfg(unix)]
mod package_store_followups;

mod plugin_manifest_commands;

mod plugin_manifest_events;

mod plugin_release_contract;

#[cfg(unix)]
mod plugin_release_materialize;

#[cfg(unix)]
mod pluginverify_contract;

#[cfg(unix)]
mod private_receipt_preflight;

#[cfg(unix)]
mod publish_admission_contract;

#[cfg(unix)]
mod publish_contract;

#[cfg(unix)]
mod publish_git_ownership_contract;

#[cfg(unix)]
mod reader_isolation_contract;

#[cfg(unix)]
mod registry_index;

mod release_sign;

#[cfg(unix)]
mod riela_packages;

#[cfg(unix)]
mod runner_contract;

#[cfg(unix)]
mod scanner_contract;

#[cfg(unix)]
mod skills_contract;

#[cfg(unix)]
mod store_lock_contract;

mod trust_root;
