#![forbid(unsafe_code)]

#[path = "../bundle_command_support/mod.rs"]
mod bundle_command_support;
#[path = "../cli_gc_support/mod.rs"]
mod cli_gc_support;
#[path = "../common/mod.rs"]
mod common;
#[path = "../support/short_socket.rs"]
mod short_socket;
#[path = "../support_git/mod.rs"]
mod support_git;
#[path = "../work_task_support/mod.rs"]
mod work_task_support;

mod autonomy_outbox_constructor;
mod bot_host;
mod canonical_thread_producer;
mod chat_end_to_end;
mod cli_auth;
mod cli_board;
#[cfg(any(target_os = "linux", target_os = "macos"))]
mod cli_bundle_container_command;
mod cli_canonical_plugin;
mod cli_canonical_symlink;
mod cli_catalog;
mod cli_custom_namespace;
mod cli_d39_config_and_flags;
mod cli_d39_db_workflows_and_packages;
mod cli_docs_drift;
mod cli_drone;
mod cli_environment;
mod cli_events;
mod cli_events_parity;
mod cli_exec;
#[cfg(unix)]
mod cli_exec_overrides;
mod cli_gc_envelope;
#[cfg(unix)]
mod cli_gc_ownership;
mod cli_gc_retention;
mod cli_graphql;
mod cli_help;
mod cli_hook;
mod cli_installed_parent_commands;
mod cli_instance;
mod cli_intent_compat;
mod cli_inventory;
mod cli_knowledge;
mod cli_list_envelopes;
mod cli_maintenance;
#[cfg(target_os = "linux")]
mod cli_media_attachment;
mod cli_mesh;
mod cli_nested_cycle;
mod cli_node_package_contract;
mod cli_package_derived;
mod cli_package_migration;
mod cli_package_pinned_registry;
mod cli_package_registry;
mod cli_package_typed_paths;
mod cli_plugin;
#[cfg(unix)]
mod cli_plugin_acquire;
#[cfg(unix)]
mod cli_plugin_bindir;
#[cfg(unix)]
mod cli_plugin_exec_stream;
#[cfg(target_os = "macos")]
mod cli_plugin_trust;
mod cli_provider_contract;
mod cli_research;
mod cli_routine;
#[cfg(unix)]
mod cli_run_admission_diagnostics;
#[cfg(unix)]
mod cli_run_fanout_change_tracking;
mod cli_run_instance;
mod cli_run_overrides;
mod cli_run_remote;
#[cfg(unix)]
mod cli_sandbox_container;
#[cfg(unix)]
mod cli_sandbox_run;
mod cli_search;
mod cli_send;
mod cli_serve;
mod cli_serve_external_fanout;
mod cli_serve_graphql_views;
mod cli_serve_monitor;
mod cli_session_loop;
#[cfg(unix)]
mod cli_session_prune;
mod cli_session_reconcile;
mod cli_session_terminal;
mod cli_skill_option;
mod cli_specialist_serve;
#[cfg(unix)]
mod cli_specialist_tracker;
#[cfg(unix)]
mod cli_standalone_installed;
mod cli_stores_composition;
mod cli_success_coverage;
mod cli_success_loop;
mod cli_success_task;
mod cli_success_voice;
mod cli_superseded;
#[cfg(unix)]
mod cli_task_takeover;
mod cli_template_run;
mod cli_topic;
mod cli_validate_template_schema;
#[cfg(unix)]
mod cli_vendor_resume;
mod cli_voice;
mod cli_work;
mod cli_work_package;
mod cli_work_package_callees;
mod cli_work_specialist;
mod cli_work_task;
mod cli_work_task_cross_workflow;
#[cfg(unix)]
mod cli_work_task_remote;
mod cli_workflow;
mod cli_workflow_attachment;
mod cli_workflow_derived;
mod cli_workflow_paths;
mod cli_workflow_versions;
mod drone_launcher;
mod jev_relevance;
mod merge_gate_extension;
mod merge_gate_inventory;
mod mesh_composition_wiring;
mod mesh_e2e;
mod orchestration_e2e;
mod run_apple_container;
mod run_direct;
#[cfg(unix)]
mod run_git_grant;
mod run_grants;
#[cfg(target_os = "macos")]
mod run_greeting_container;
#[cfg(unix)]
mod run_hidden_worker;
mod send_escalation;
#[cfg(any(target_os = "macos", target_os = "linux"))]
mod serve_autonomy_e2e;
mod surface_upstream_blocked;
