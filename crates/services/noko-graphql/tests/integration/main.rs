#![forbid(unsafe_code)]

#[cfg(unix)]
mod resume_fixture_support;

mod authenticated_owner_guard;
#[cfg(unix)]
mod builtin_factory;
#[cfg(unix)]
mod execution_branch_projection_resume;
#[cfg(unix)]
mod execution_continuation;
#[cfg(unix)]
mod execution_external_fanout;
#[cfg(unix)]
mod execution_launch;
#[cfg(unix)]
mod execution_launch_controls;
#[cfg(unix)]
mod execution_launch_linked;
#[cfg(unix)]
mod execution_launch_overrides;
#[cfg(unix)]
mod execution_overrides;
#[cfg(unix)]
mod execution_projection;
#[cfg(unix)]
mod execution_rerun;
mod execution_rerun_options;
mod handover_boundary;
#[cfg(unix)]
pub(crate) mod handover_disk;
#[cfg(unix)]
mod handover_owner_loss;
#[cfg(unix)]
mod handover_producer;
#[cfg(unix)]
mod handover_runtime_cancellation;
#[cfg(unix)]
mod handover_takeover_options;
#[cfg(unix)]
mod host_plugin_provider;
#[cfg(unix)]
mod host_registry_provider;
#[cfg(unix)]
mod host_routine_provider;
mod inventory;
mod manager_control;
#[cfg(unix)]
mod native_execution;
mod operator_control;
#[cfg(target_os = "macos")]
mod plugin_trust;
mod preflight;
mod providers_graphql;
mod retained_scope_policy;
#[cfg(unix)]
mod sdl_contract;
#[cfg(unix)]
mod work_handover_composed;
mod workflow_registry_schema;
