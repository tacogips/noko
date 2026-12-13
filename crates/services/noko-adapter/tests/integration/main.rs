#![forbid(unsafe_code)]

mod agent_routes;
#[cfg(unix)]
mod antigravity_route;
#[cfg(unix)]
mod array_gather_runner;
mod builtin_array_gather;
mod builtin_cache;
#[cfg(unix)]
mod builtin_composition;
mod builtin_data_runtime;
mod builtin_discovery;
mod builtin_durable_queue;
mod builtin_kv;
mod builtin_memory;
mod builtin_progress_tracker;
mod builtin_public_web;
mod builtin_record_manifest;
#[cfg(unix)]
mod builtin_routine;
mod builtin_snapshot;
mod builtin_snapshot_rotate;
mod builtin_snapshot_scan;
mod builtin_utterance_match;
mod builtin_write_intent;
mod command_result;
#[cfg(unix)]
mod command_result_dispatch;
#[cfg(target_os = "linux")]
mod d22_engine_acceptance;
mod data_transform_select;
#[cfg(target_os = "macos")]
mod instagram_authored;
mod native_apple_container;
#[cfg(target_os = "macos")]
mod native_fail_stop;
mod native_lifecycle;
#[cfg(unix)]
mod persona_router;
#[cfg(unix)]
mod session_reuse;
#[cfg(unix)]
mod vendor_resume;
mod web_authored;
#[cfg(target_os = "macos")]
mod web_authored_launch;
#[cfg(unix)]
mod worker_exec;
#[cfg(target_os = "macos")]
mod workflow_plugin;
#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
mod x_reader_launch_smoke;
mod x_workflow;
