//! SQLite-backed execution for `noko package run` and `noko package temp-run` (D39 §5.4).
#![forbid(unsafe_code)]

use std::{
    collections::{BTreeMap, BTreeSet},
    io::ErrorKind,
    path::{Path, PathBuf},
    sync::Arc,
};

use noko_clock::{Clock, SystemClock};
use noko_fsafe::Root;
use noko_graphql::{
    execution::{
        DirectDriverRegistration, ExecuteWorkflowInput, ExecutionFactory, ExecutionRejection,
        LaunchControls, SqliteExecutionProvider, TrustedWorkflow,
    },
    registry::WorkflowJsonObject,
};
use noko_pkg::{
    installed::{InstalledError, InstalledReader},
    integrity::inspect_pinned_package,
    materialize,
};
use noko_registry::{
    IntegrityStatus,
    bundle::{
        loader::AuthoredOverlay,
        noderef::NodeRefError,
        resolved::{BundleError, BundleSource},
    },
};
use noko_runner::{
    dispatch::{
        BackendEventReceipt,
        driver::{DispatchDriver, DispatchNode},
    },
    runner::execution::StepExecutionDriver,
};
use noko_server::builtin_execution::{AgentRouteSource, SqliteBackendEventReceipt, UnroutedOutput};
use noko_session::{FailureKind, SessionSnapshot, SessionStatus};
use noko_store_sqlite::workflows::{
    AdmittedWorkflow, AssetKind, CallerVisibility, PackageOwner, PackageScope as DbPackageScope,
    WorkflowListFilter, WorkflowSourceKind, list_visible_workflows, populate_ephemeral_workflows,
    read_package_sync_state,
};
use noko_workflow::{
    agent_node::{default_backend, payload_node_type},
    model::NodeKind,
    validate::{NodePayloads, PluginCatalog, ValidatedWorkflow, ValidationContext},
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use crate::{
    cli::exit::ExitStatus,
    composition::{
        Composition,
        execution::{
            build::db_stage::{materialize_bundle_for_db, reconstruct_and_stage_db_workflow},
            host,
            owner::local_owner,
            resolve::{AdmittedDbSnapshot, resolve_db_workflow},
            scenario,
        },
        session_store::LocalSessionStore,
    },
};

use super::{Command, scope, support::typed_path, sync};

impl Command {
    pub(super) async fn run_package(
        &self,
        ctx: &Composition,
        cwd: &Path,
        cancel: &CancellationToken,
    ) -> Result<ExitStatus, String> {
        let name = self.one()?;
        let path = typed_path(cwd, name)?;
        let cwd = cwd.canonicalize().map_err(|e| e.to_string())?;
        let home = ctx.home.canonicalize().map_err(|e| e.to_string())?;
        let app_root = ctx
            .app_root
            .strip_prefix(&ctx.home)
            .map(|relative| home.join(relative))
            .unwrap_or_else(|_| ctx.app_root.clone());
        let runtime_ctx = Composition::from_parts(
            ctx.parity_overrides.clone(),
            ctx.env.clone(),
            home,
            cwd.clone(),
            app_root,
            ctx.executable.clone(),
        );

        let target = scope(&runtime_ctx, &cwd, self.option("scope"))?;
        let selected_scope = target.db_scope();
        let session_store = LocalSessionStore::open(&runtime_ctx).map_err(|e| e.to_string())?;

        let (entry_workflow_id, snapshot, include_ephemeral) = if path.is_dir() || path.is_file() {
            prepare_ephemeral_package_run(
                &runtime_ctx,
                &session_store,
                &cwd,
                &path,
                selected_scope,
            )?
        } else {
            if self.operation == "temp-run" {
                return Err(format!("package path not found: {name}"));
            }
            prepare_installed_package_run(
                &runtime_ctx,
                &session_store,
                &target,
                selected_scope,
                name,
            )?
        };

        execute_db_workflow(
            self,
            &runtime_ctx,
            &cwd,
            session_store,
            &entry_workflow_id,
            &snapshot,
            Some(selected_scope),
            include_ephemeral,
            cancel,
        )
        .await
    }
}

fn prepare_installed_package_run(
    ctx: &Composition,
    session_store: &LocalSessionStore,
    target: &super::PackageScope<'_>,
    selected_scope: DbPackageScope,
    package_name: &str,
) -> Result<(String, AdmittedDbSnapshot, bool), String> {
    let canonical_store_root = target
        .root
        .canonicalize()
        .unwrap_or_else(|_| target.root.clone());
    let store_root_str = canonical_store_root.to_string_lossy().into_owned();

    // Verify store sync status under shared guard without ever falling back to disk scanning.
    let packages_dir = target.root.join("packages");
    match std::fs::symlink_metadata(&packages_dir) {
        Ok(_) => {
            if packages_dir.join(".pkg-txn.json").exists() {
                return Err("pending package transaction".into());
            }
            if packages_dir.join(".packages.lock").exists() {
                let reader = InstalledReader::new(packages_dir, target.lock_root.clone());
                let observed_digest = reader
                    .with_shared_guard_and_lock_digest(|_guard, digest| {
                        Ok(digest.map(str::to_owned))
                    })
                    .map_err(|err| match err {
                        InstalledError::PendingPackageTransaction => {
                            "pending package transaction".to_owned()
                        }
                        other => other.to_string(),
                    })?;
                if let Some(digest) = observed_digest {
                    let normalized = sync::normalize_lock_digest(&digest);
                    let sync_state = read_package_sync_state(
                        &session_store.store,
                        selected_scope,
                        &store_root_str,
                    )
                    .map_err(|e| e.to_string())?;
                    if sync_state.is_none_or(|st| st.lock_digest != normalized) {
                        return Err(sync::UNSYNCED_HINT.into());
                    }
                }
            }
        }
        Err(err) if err.kind() == ErrorKind::NotFound => {}
        Err(err) => return Err(err.to_string()),
    }

    let visibility = CallerVisibility {
        project_store_root: (selected_scope == DbPackageScope::Project)
            .then(|| store_root_str.clone()),
        requested_scope: Some(selected_scope),
    };
    let rows = list_visible_workflows(
        &session_store.store,
        &WorkflowListFilter {
            visibility,
            source_kind: Some(WorkflowSourceKind::Package),
            package_name: Some(package_name.to_owned()),
            active: Some(true),
            query: None,
        },
    )
    .map_err(|e| e.to_string())?;

    let matching: Vec<_> = rows
        .into_iter()
        .filter(|row| {
            row.source_scope == Some(selected_scope)
                && row.source_store_root.as_deref() == Some(store_root_str.as_str())
                && row.source_package.as_deref() == Some(package_name)
        })
        .collect();

    if matching.is_empty() {
        return Err(format!(
            "installed package '{package_name}' not found in database; {}",
            sync::UNSYNCED_HINT
        ));
    }

    let entry_id = if matching.len() == 1 {
        matching[0].id.clone()
    } else if let Some(exact) = matching.iter().find(|row| row.id == package_name) {
        exact.id.clone()
    } else {
        let ids: Vec<&str> = matching.iter().map(|r| r.id.as_str()).collect();
        return Err(format!(
            "installed package '{package_name}' contains multiple workflows ({}); run one directly with 'noko run <workflow-id>'",
            ids.join(", ")
        ));
    };

    let snapshot = resolve_db_workflow(ctx, session_store, &entry_id, Some(selected_scope), false)
        .map_err(|e| e.to_string())?;
    Ok((entry_id, snapshot, false))
}

fn prepare_ephemeral_package_run(
    ctx: &Composition,
    session_store: &LocalSessionStore,
    cwd: &Path,
    path: &Path,
    selected_scope: DbPackageScope,
) -> Result<(String, AdmittedDbSnapshot, bool), String> {
    let _archived;
    let pkg_dir = if path.is_file() {
        _archived = materialize::archive(path, cwd, None, None).map_err(|e| e.to_string())?;
        _archived.root().to_path_buf()
    } else {
        path.to_path_buf()
    };

    let pkg_root = Root::open(&pkg_dir, true, None).map_err(|e| e.to_string())?;
    let canonical_pkg_dir = pkg_root.stable_path().map_err(|e| e.to_string())?;
    let inspection = inspect_pinned_package(&pkg_root).map_err(|e| e.to_string())?;
    let view = inspection.registry_view(None).map_err(|e| e.to_string())?;
    if view.integrity == IntegrityStatus::Mismatch {
        return Err("package integrity checksum mismatch".into());
    }
    if view.workflows.is_empty() {
        return Err("package contains no workflows".into());
    }

    let mut in_batch_workflows: BTreeMap<String, PathBuf> = BTreeMap::new();
    for wf_entry in &view.workflows {
        let wf_path = if wf_entry.path.as_os_str().is_empty() {
            canonical_pkg_dir.clone()
        } else {
            canonical_pkg_dir.join(&wf_entry.path)
        };
        in_batch_workflows.insert(wf_entry.id.clone(), wf_path);
    }

    let plugin_catalog = sync::default_plugin_catalog_for(ctx);
    let validation_ctx = ValidationContext {
        catalog: &plugin_catalog,
        actions: &[],
    };

    // Materialize and validate EVERY workflow in the package BEFORE populating temp tables.
    let mut admitted: Vec<AdmittedWorkflow> = Vec::with_capacity(view.workflows.len());
    for wf_entry in &view.workflows {
        let wf_path = if wf_entry.path.as_os_str().is_empty() {
            canonical_pkg_dir.clone()
        } else {
            canonical_pkg_dir.join(&wf_entry.path)
        };
        let wf = materialize_bundle_for_db(
            &wf_path,
            |parent_id| {
                if let Some(local_path) = in_batch_workflows.get(parent_id) {
                    return Ok(BundleSource::direct(local_path)?);
                }
                resolve_external_parent_from_main(ctx, session_store, parent_id)
            },
            &validation_ctx,
        )
        .map_err(|e| {
            format!(
                "invalid workflow '{}' in package '{}': {e}",
                wf_entry.id, view.name
            )
        })?;
        admitted.push(wf);
    }

    let entry_id = if admitted.len() == 1 {
        admitted[0].id.clone()
    } else if let Some(exact) = admitted.iter().find(|wf| wf.id == view.name) {
        exact.id.clone()
    } else {
        admitted[0].id.clone()
    };

    let owner = PackageOwner {
        scope: selected_scope,
        store_root: canonical_pkg_dir.to_string_lossy().into_owned(),
        package_name: view.name.clone(),
        package_version: Some(view.version.clone()),
    };

    // Populate connection-scoped SQLite TEMP tables (zero mutation to main.workflows).
    session_store
        .store
        .transaction(|tx| {
            populate_ephemeral_workflows(tx.connection(), &owner, &admitted)
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
        })
        .map_err(|e| e.to_string())?;

    let snapshot = resolve_db_workflow(ctx, session_store, &entry_id, Some(selected_scope), true)
        .map_err(|e| e.to_string())?;
    Ok((entry_id, snapshot, true))
}

fn resolve_external_parent_from_main(
    ctx: &Composition,
    session_store: &LocalSessionStore,
    parent_id: &str,
) -> Result<BundleSource, BundleError> {
    let parent_err = |msg: String| BundleError::Shared(NodeRefError::Source(msg));
    let snapshot = resolve_db_workflow(ctx, session_store, parent_id, None, false)
        .map_err(|e| parent_err(e.to_string()))?;
    let mut files: BTreeMap<String, Vec<u8>> = BTreeMap::new();
    files.insert(
        "workflow.json".into(),
        snapshot.record.definition_json.into_bytes(),
    );
    for asset in snapshot.assets {
        if asset.kind == AssetKind::File
            && let Some(bytes) = asset.content
        {
            files.insert(asset.relative_path, bytes);
        }
    }
    let overlay = AuthoredOverlay::new(files).map_err(|e| parent_err(e.to_string()))?;
    BundleSource::overlay(
        PathBuf::from(format!("/db-workflow/{}", snapshot.record.id)),
        overlay,
    )
    .map_err(|e| parent_err(e.to_string()))
}

struct DbWorkflowFactory {
    ctx: Composition,
    session_store: Arc<LocalSessionStore>,
    staging_parent: PathBuf,
    scope: Option<DbPackageScope>,
    include_ephemeral: bool,
    plugin_catalog: PluginCatalog,
    monitored: Arc<dyn StepExecutionDriver>,
    clock: Arc<dyn Clock>,
}

impl ExecutionFactory for DbWorkflowFactory {
    fn resolve(
        &self,
        name: &str,
        _instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        let snapshot = resolve_db_workflow(
            &self.ctx,
            &self.session_store,
            name,
            self.scope,
            self.include_ephemeral,
        )
        .map_err(|e| ExecutionRejection {
            code: "INVALID_EXECUTION".into(),
            message: e.to_string(),
        })?;
        let validation_ctx = ValidationContext {
            catalog: &self.plugin_catalog,
            actions: &[],
        };
        let staged =
            reconstruct_and_stage_db_workflow(&snapshot, &self.staging_parent, &validation_ctx)
                .map_err(|e| ExecutionRejection {
                    code: "INVALID_EXECUTION".into(),
                    message: e.to_string(),
                })?;
        let max_loop_iterations = staged.definition.effective_loop_limit();
        Ok(TrustedWorkflow {
            name: name.to_owned(),
            definition: staged.definition,
            payloads: staged.payloads,
            catalog: self.plugin_catalog.clone(),
            actions: Vec::new(),
            max_loop_iterations,
        })
    }

    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let source = workflow.definition.authored();
        let mut nodes = BTreeMap::new();
        for step in &workflow.steps {
            let node = source
                .nodes
                .iter()
                .chain(&source.node_registry)
                .find(|node| node.id == step.step.node_id)
                .ok_or_else(|| ExecutionRejection {
                    code: "INVALID_EXECUTION".into(),
                    message: format!("unknown node '{}'", step.step.node_id.as_str()),
                })?;
            match &node.kind {
                NodeKind::Agent(_) | NodeKind::Command(_) | NodeKind::Container(_) => {
                    nodes.insert(node.id.clone(), DispatchNode::Monitored);
                }
                NodeKind::Registry(reg) if reg.plugin.is_none() => {
                    let kind = payloads
                        .get(&node.id)
                        .and_then(|p| payload_node_type(p, default_backend(&source.defaults)));
                    if kind.is_some_and(|k| matches!(k, "agent" | "command" | "container")) {
                        nodes.insert(node.id.clone(), DispatchNode::Monitored);
                    } else {
                        return Err(ExecutionRejection {
                            code: "INVALID_EXECUTION".into(),
                            message: format!("unsupported registry node '{}'", node.id.as_str()),
                        });
                    }
                }
                NodeKind::Projection(_) => {
                    nodes.insert(node.id.clone(), DispatchNode::Projection);
                }
                NodeKind::Plugin(_) | NodeKind::Registry(_) => {
                    nodes.insert(
                        node.id.clone(),
                        DispatchNode::Plugin {
                            input: Value::Null,
                            attachments: Vec::new(),
                        },
                    );
                }
                NodeKind::Sleep(_) => {
                    return Err(ExecutionRejection {
                        code: "INVALID_EXECUTION".into(),
                        message: format!("unsupported sleep node '{}'", node.id.as_str()),
                    });
                }
            }
        }
        Ok(DispatchDriver {
            workflow: Arc::new(workflow.clone()),
            nodes,
            monitored: self.monitored.clone(),
            output: Arc::new(UnroutedOutput),
            clock: self.clock.clone(),
            plugin_resolver: None,
            plugin_executor: None,
            projector: Arc::new(UnroutedOutput),
            distributed: None,
        })
    }
}

#[allow(clippy::too_many_arguments)]
async fn execute_db_workflow(
    command: &Command,
    ctx: &Composition,
    working_dir: &Path,
    session_store: LocalSessionStore,
    workflow_id: &str,
    snapshot: &AdmittedDbSnapshot,
    scope: Option<DbPackageScope>,
    include_ephemeral: bool,
    cancel: &CancellationToken,
) -> Result<ExitStatus, String> {
    let runtime_cfg = ctx.runtime_config().map_err(|e| e.to_string())?;
    let vars = parse_variables(command)?;
    let node_patch = match command.option("node-patch") {
        Some(raw) => {
            let value: Value =
                serde_json::from_str(raw).map_err(|_| "--node-patch requires a JSON object")?;
            Some(WorkflowJsonObject::new(value).ok_or("--node-patch requires a JSON object")?)
        }
        None => None,
    };

    if !include_ephemeral {
        let scenario = command
            .option("mock-scenario")
            .map(|raw| typed_path(working_dir, raw))
            .transpose()?;
        let catalog_scope = match scope {
            Some(DbPackageScope::Project) => noko_registry::catalog::WorkflowScope::Project,
            Some(DbPackageScope::User) => noko_registry::catalog::WorkflowScope::User,
            None => noko_registry::catalog::WorkflowScope::Auto,
        };
        let store_handle = session_store.store.clone();
        let (execution, workflow_name, _) =
            crate::composition::execution::build::build_with_overrides(
                ctx,
                crate::composition::execution::build::LocalExecutionConfig {
                    sandbox_policy: None,
                    working_dir: working_dir.to_path_buf(),
                    store: session_store,
                    artifact_root: runtime_cfg.paths.artifact_root.clone(),
                    scenario,
                    workflow_ref: crate::composition::execution::resolve::WorkflowRef::Registered(
                        workflow_id.to_owned(),
                    ),
                    scope: catalog_scope,
                },
                &Default::default(),
            )
            .await
            .map_err(|e| e.to_string())?;
        let runtime_variables = if vars.as_object().is_some_and(|m| !m.is_empty()) {
            Some(WorkflowJsonObject::new(vars).ok_or("variables must be a JSON object")?)
        } else {
            None
        };
        let input = ExecuteWorkflowInput {
            topic: None,
            workflow_name,
            runtime_variables,
            instance_identity: None,
            node_patch,
            disable_default_loop_guard: command.flag("disable-default-loop-guard").then_some(true),
            max_loop_iterations: parse_opt_i32(command, "max-loop-iterations")?,
            default_timeout_ms: parse_opt_i32(command, "default-timeout-ms")?,
            stall_recovery: None,
            max_concurrency: parse_opt_i32(command, "max-concurrency")?,
            max_steps: parse_opt_i32(command, "max-steps")?,
            bot_id: None,
        };
        let controls = LaunchControls::default();
        let payload = tokio::select! {
            biased;
            _ = cancel.cancelled() => return Ok(ExitStatus::Failure),
            result = execution.launch(input, controls) => {
                result.map_err(|e| format!("{}: {}", e.code, e.message))?
            }
        };
        let (_, final_snapshot) = store_handle
            .load_owned_snapshot(
                &noko_session::SessionId::new(&payload.session_id).map_err(|e| e.to_string())?,
                local_owner().id(),
            )
            .map_err(|e| e.to_string())?
            .ok_or_else(|| "session snapshot unavailable after execution".to_owned())?;
        emit_output(command.option("output").unwrap_or("text"), &final_snapshot);
        return Ok(final_status(&final_snapshot));
    }

    let staging_parent = runtime_cfg.paths.artifact_root.join("db-workflow-staging");
    let plugin_catalog = sync::default_plugin_catalog_for(ctx);
    let validation_ctx = ValidationContext {
        catalog: &plugin_catalog,
        actions: &[],
    };
    let staged = reconstruct_and_stage_db_workflow(snapshot, &staging_parent, &validation_ctx)
        .map_err(|e| e.to_string())?;

    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let receipt: Arc<dyn BackendEventReceipt> =
        Arc::new(SqliteBackendEventReceipt::new(session_store.store.clone()));

    let (source, identity) = if let Some(scenario_raw) = command.option("mock-scenario") {
        let scenario_path = typed_path(working_dir, scenario_raw)?;
        let (mut loaded_scenario, hash) =
            scenario::load(&scenario_path).map_err(|e| e.to_string())?;
        let agent_nodes: BTreeSet<String> = staged
            .definition
            .authored()
            .nodes
            .iter()
            .chain(&staged.definition.authored().node_registry)
            .filter(|n| {
                matches!(n.kind, NodeKind::Agent(_))
                    || matches!(
                        &n.kind,
                        NodeKind::Registry(r)
                            if r.plugin.is_none()
                                && staged.payloads.get(&n.id).and_then(|p| {
                                    payload_node_type(
                                        p,
                                        default_backend(&staged.definition.authored().defaults),
                                    )
                                }) == Some("agent")
                    )
            })
            .map(|n| n.id.as_str().to_owned())
            .collect();
        loaded_scenario.retain_nodes(&agent_nodes);
        loaded_scenario
            .ensure_covers(&agent_nodes)
            .map_err(|e| e.to_string())?;
        let steps = staged
            .definition
            .steps()
            .iter()
            .map(|s| (s.id.as_str().to_owned(), s.node_id.as_str().to_owned()))
            .collect();
        let driver = loaded_scenario
            .into_driver(steps)
            .map_err(|e| e.to_owned())?;
        let hex = hash.iter().map(|b| format!("{b:02x}")).collect::<String>();
        (
            AgentRouteSource::Scenario(Arc::new(driver)),
            format!("noko-cli/scenario/{hex}"),
        )
    } else {
        let agent_host =
            host::agent_route_host(ctx, working_dir.to_path_buf(), clock.clone(), None, None);
        (
            AgentRouteSource::Agents(agent_host),
            "noko-cli/monitored/v1".into(),
        )
    };

    let mut driver = host::monitored_routes_with_native(
        &source,
        staged.definition.authored(),
        &staged.payloads,
        clock.clone(),
        receipt,
    )
    .map_err(|e| format!("{}: {}", e.code, e.message))?;
    host::bind_fanout_workspace(&mut driver, working_dir);
    let monitored: Arc<dyn StepExecutionDriver> = Arc::new(driver);

    let session_store = Arc::new(session_store);
    let factory: Arc<dyn ExecutionFactory> = Arc::new(DbWorkflowFactory {
        ctx: ctx.clone(),
        session_store: session_store.clone(),
        staging_parent,
        scope,
        include_ephemeral,
        plugin_catalog,
        monitored: monitored.clone(),
        clock: clock.clone(),
    });

    let registration =
        DirectDriverRegistration::new(identity, monitored).map_err(|e| e.to_owned())?;
    let provider = SqliteExecutionProvider::new(session_store.store.clone(), factory, clock)
        .with_local_routes()
        .with_execution_locks(session_store.locks.clone())
        .with_direct_driver(registration);

    let runtime_variables = if vars.as_object().is_some_and(|m| !m.is_empty()) {
        Some(WorkflowJsonObject::new(vars).ok_or("variables must be a JSON object")?)
    } else {
        None
    };

    let input = ExecuteWorkflowInput {
        topic: None,
        workflow_name: workflow_id.to_owned(),
        runtime_variables,
        instance_identity: None,
        node_patch,
        disable_default_loop_guard: command.flag("disable-default-loop-guard").then_some(true),
        max_loop_iterations: parse_opt_i32(command, "max-loop-iterations")?,
        default_timeout_ms: parse_opt_i32(command, "default-timeout-ms")?,
        stall_recovery: None,
        max_concurrency: parse_opt_i32(command, "max-concurrency")?,
        max_steps: parse_opt_i32(command, "max-steps")?,
        bot_id: None,
    };

    let controls = LaunchControls::default();
    let owner = local_owner();
    let payload = tokio::select! {
        biased;
        _ = cancel.cancelled() => return Ok(ExitStatus::Failure),
        result = provider.execute_controlled_workflow(&owner, input, None, controls) => {
            result.map_err(|e| format!("{}: {}", e.code, e.message))?
        }
    };

    let (_, final_snapshot) = session_store
        .store
        .load_owned_snapshot(
            &noko_session::SessionId::new(&payload.session_id).map_err(|e| e.to_string())?,
            local_owner().id(),
        )
        .map_err(|e| e.to_string())?
        .ok_or_else(|| "session snapshot unavailable after execution".to_owned())?;

    emit_output(command.option("output").unwrap_or("text"), &final_snapshot);
    Ok(final_status(&final_snapshot))
}

fn parse_opt_i32(command: &Command, name: &str) -> Result<Option<i32>, String> {
    command
        .option(name)
        .map(|raw| {
            raw.parse::<i32>()
                .map_err(|_| format!("invalid integer for --{name}: {raw}"))
        })
        .transpose()
}

fn parse_variables(command: &Command) -> Result<Value, String> {
    let mut map = serde_json::Map::new();
    let mut merge = |data: &str| -> Result<(), String> {
        let value: Value = serde_json::from_str(data).map_err(|e| e.to_string())?;
        let object = value.as_object().ok_or("variables must be a JSON object")?;
        map.extend(object.clone());
        Ok(())
    };
    if let Some(source) = command.option("variables") {
        let content = if let Some(path) = source.strip_prefix('@') {
            std::fs::read_to_string(path).map_err(|e| e.to_string())?
        } else {
            source.to_owned()
        };
        merge(&content)?;
    }
    if let Some(path) = command.option("variables-file") {
        merge(&std::fs::read_to_string(path).map_err(|e| e.to_string())?)?;
    }
    for pair in command.values("var") {
        let (key, value) = pair.split_once('=').ok_or("--var requires k=v")?;
        map.insert(
            key.into(),
            serde_json::from_str(value).unwrap_or_else(|_| Value::String(value.into())),
        );
    }
    Ok(Value::Object(map))
}

fn emit_output(mode: &str, snapshot: &SessionSnapshot) {
    let accepted = snapshot
        .executions
        .iter()
        .rev()
        .find_map(|e| e.accepted_output.clone())
        .unwrap_or(Value::Null);
    match mode {
        "json" => println!(
            "{}",
            json!({
                "sessionId": snapshot.session_id.as_str(),
                "status": format!("{:?}", snapshot.status),
                "output": accepted,
            })
        ),
        "jsonl" => println!(
            "{}",
            json!({
                "type": "session_finished",
                "sessionId": snapshot.session_id.as_str(),
                "status": format!("{:?}", snapshot.status),
                "output": accepted,
            })
        ),
        _ => {
            if !accepted.is_null() {
                println!("{accepted}");
            }
        }
    }
}

fn final_status(snapshot: &SessionSnapshot) -> ExitStatus {
    match snapshot.status {
        SessionStatus::Completed => ExitStatus::Success,
        SessionStatus::Suspended => ExitStatus::HandoverSuspended,
        SessionStatus::Failed if snapshot.failure_kind == Some(FailureKind::LoopNotConverging) => {
            ExitStatus::LoopGate
        }
        _ => ExitStatus::Failure,
    }
}
