//! Instance operations served by the authenticated local control socket.
use super::store;
use crate::composition::{
    Composition, env,
    execution::{build::LocalExecutionConfig, host_overrides::HostOverrides, resolve},
    execution_factory::RequestExecutionFactory,
    serve::ServeState,
    session_store::LocalSessionStore,
};
use noko_graphql::{
    execution::{ExecuteWorkflowInput, LaunchControls},
    registry::WorkflowJsonObject,
};
use noko_registry::catalog::WorkflowScope;
use noko_session::{FailureKind, SessionId, SessionStatus, SessionStore};
use noko_workflow::instance::configuration::Definition;
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    path::Path,
    sync::{Arc, Mutex, OnceLock},
    time::{Duration, Instant},
};
use tokio_util::sync::CancellationToken;

#[derive(Clone)]
struct Run {
    id: u64,
    instance: String,
    reason: Option<String>,
    session: Option<String>,
    status: String,
    cancel: CancellationToken,
    exit_code: Option<i32>,
}
#[derive(Default)]
struct State {
    runs: Vec<Run>,
    next_id: u64,
    generations: BTreeMap<String, u64>,
    environments: BTreeMap<String, BTreeMap<String, String>>,
}
static STATE: OnceLock<Mutex<State>> = OnceLock::new();
fn state() -> &'static Mutex<State> {
    STATE.get_or_init(|| Mutex::new(State::default()))
}
fn lock() -> Result<std::sync::MutexGuard<'static, State>, String> {
    state()
        .lock()
        .map_err(|_| "instance state lock poisoned".into())
}
fn field<'a>(args: &'a Value, key: &str) -> Option<&'a str> {
    args.get(key).and_then(Value::as_str)
}
fn flag(args: &Value, key: &str) -> bool {
    args.get(key).and_then(Value::as_bool).unwrap_or(false)
}
fn timeout(args: &Value) -> Duration {
    Duration::from_secs(
        args.get("timeoutSeconds")
            .and_then(Value::as_u64)
            .unwrap_or(30),
    )
}
fn context(args: &Value) -> Result<Composition, String> {
    let mut ctx = env::capture().map_err(|e| e.to_string())?;
    if let Some(cwd) = field(args, "cwd") {
        let path = Path::new(cwd);
        ctx.cwd = if path.is_absolute() {
            path.to_owned()
        } else {
            ctx.cwd.join(path)
        };
    }
    Ok(ctx)
}
fn definition(ctx: &Composition, args: &Value) -> Result<(Definition, String), String> {
    let id = field(args, "identity")
        .or_else(|| field(args, "instance"))
        .ok_or("instance identity required")?;
    store::get_with_workflow_scope(
        &ctx.home,
        &ctx.cwd,
        id,
        field(args, "instanceScope").unwrap_or("all"),
    )
}
fn workflow_scope(scope: &str) -> WorkflowScope {
    match scope {
        "user" => WorkflowScope::User,
        "project" => WorkflowScope::Project,
        _ => WorkflowScope::Auto,
    }
}
fn key(ctx: &Composition, id: &str) -> String {
    format!(
        "{:?}:{}:{id}",
        super::profile::current_root(),
        ctx.cwd.display()
    )
}
fn active(run: &Run) -> bool {
    matches!(run.status.as_str(), "starting" | "running")
}

fn response(run: &Run) -> Value {
    json!({"sessionId":run.session,"status":run.status,"exitCode":run.exit_code,"reason":run.reason})
}
async fn wait_for<F>(
    duration: Option<Duration>,
    interval: Duration,
    cancel: &CancellationToken,
    mut f: F,
) -> Result<Value, String>
where
    F: FnMut() -> Result<Option<Value>, String>,
{
    let deadline = duration.and_then(|duration| Instant::now().checked_add(duration));
    loop {
        if cancel.is_cancelled() {
            return Err("server shutting down".into());
        }
        if let Some(value) = f()? {
            return Ok(value);
        }
        let sleep = if let Some(deadline) = deadline {
            if Instant::now() >= deadline {
                return Err("operation timed out".into());
            }
            interval.min(deadline.saturating_duration_since(Instant::now()))
        } else {
            interval
        };
        tokio::select! {
            () = cancel.cancelled() => return Err("request cancelled or server shutting down".into()),
            () = tokio::time::sleep(sleep) => {}
        }
    }
}
async fn resolve_environment(
    ctx: &Composition,
    def: &Definition,
) -> Result<BTreeMap<String, String>, String> {
    use noko_workflow::instance::configuration::EnvironmentFormat;
    use tokio::io::AsyncReadExt;
    let mut values = def.configuration.environment_variables.clone();
    if let Some(resolution) = &def.configuration.environment_resolution {
        for source in &resolution.sources {
            let (program, arguments) = source
                .command
                .split_first()
                .ok_or("empty environment source command")?;
            let mut command = tokio::process::Command::new(program);
            command
                .args(arguments)
                .current_dir(&ctx.cwd)
                .env_clear()
                .env("HOME", &ctx.home)
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::null())
                .kill_on_drop(true);
            if let Some(path) = ctx.env.get("PATH") {
                command.env("PATH", path);
            }
            let timeout = Duration::try_from_secs_f64(source.timeout_seconds)
                .map_err(|_| "invalid environment source timeout")?;
            let mut child = command.spawn().map_err(|_| "environment source failed")?;
            let stdout = child.stdout.take().ok_or("environment source failed")?;
            let output = tokio::time::timeout(timeout, async {
                let mut bytes = Vec::new();
                stdout
                    .take(1024 * 1024 + 1)
                    .read_to_end(&mut bytes)
                    .await
                    .map_err(|_| "environment source failed")?;
                if bytes.len() > 1024 * 1024 {
                    return Err("environment source output too large");
                }
                let status = child
                    .wait()
                    .await
                    .map_err(|_| "environment source failed")?;
                if !status.success() {
                    return Err("environment source failed");
                }
                Ok(bytes)
            })
            .await;
            let output = match output {
                Ok(Ok(bytes)) => bytes,
                Ok(Err(error)) => {
                    let _ = child.kill().await;
                    return Err(error.into());
                }
                Err(_) => {
                    let _ = child.kill().await;
                    return Err("environment source timed out".into());
                }
            };
            let parsed: BTreeMap<String, String> = match source.format {
                EnvironmentFormat::Json => serde_json::from_slice(&output)
                    .map_err(|_| "invalid environment source output")?,
                EnvironmentFormat::Env0 => {
                    let mut map = BTreeMap::new();
                    for entry in output.split(|b| *b == 0).filter(|v| !v.is_empty()) {
                        let entry = std::str::from_utf8(entry)
                            .map_err(|_| "invalid environment source output")?;
                        let (name, value) = entry
                            .split_once('=')
                            .ok_or("invalid environment source output")?;
                        map.insert(name.to_owned(), value.to_owned());
                    }
                    map
                }
            };
            for name in &source.names {
                if let Some(value) = parsed.get(name) {
                    values.insert(name.clone(), value.clone());
                }
            }
        }
        if resolution
            .required
            .iter()
            .any(|name| !values.contains_key(name) && !ctx.env.contains_key(name))
        {
            return Err("required environment variable missing".into());
        }
    }
    Ok(values)
}
async fn environment(
    ctx: &Composition,
    def: &Definition,
    reload: bool,
    cancel: &CancellationToken,
) -> Result<Value, String> {
    let instance = key(ctx, &def.identity);
    let needs_resolution = reload || !lock()?.environments.contains_key(&instance);
    if needs_resolution {
        let values = tokio::select! {
            biased;
            () = cancel.cancelled() => return Err("request cancelled or server shutting down".into()),
            result = resolve_environment(ctx, def) => result?,
        };
        let mut state = lock()?;
        state.environments.insert(instance.clone(), values);
        if reload {
            *state.generations.entry(instance.clone()).or_default() += 1;
        }
    }
    let state = lock()?;
    let names: Vec<_> = state
        .environments
        .get(&instance)
        .into_iter()
        .flat_map(|v| v.keys())
        .collect();
    let generation = state
        .generations
        .get(&instance)
        .copied()
        .unwrap_or_default();
    Ok(json!({"instance":def.identity,"generation":generation,"names":names}))
}
fn validate(
    factory: &RequestExecutionFactory,
    ctx: &Composition,
    def: &Definition,
    scope: &str,
    args: &Value,
) -> Result<(), String> {
    let dir = field(args, "workflowDefinitionDir").map(Path::new);
    let reference = resolve::classify(&def.workflow_id, dir, &ctx.cwd);
    let working_dir = def
        .configuration
        .working_directory
        .as_ref()
        .map_or_else(|| ctx.cwd.clone(), |p| ctx.cwd.join(p));
    let store = LocalSessionStore::open(None, ctx).map_err(|e| e.to_string())?;
    let config = LocalExecutionConfig {
        sandbox_policy: None,
        working_dir,
        store,
        artifact_root: ctx.app_root.join("artifacts"),
        scenario: None,
        workflow_ref: reference,
        scope: workflow_scope(scope),
    };
    let overrides = HostOverrides {
        env: def.configuration.environment_variables.clone(),
        ..Default::default()
    };
    tokio::task::block_in_place(|| {
        tokio::runtime::Handle::current().block_on(async {
            let (execution, name, _) = factory.prepare(ctx, config, &overrides).await?;
            let trusted = execution.resolve_definition(&name).map_err(|e| e.message)?;
            let context = noko_workflow::validate::ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            };
            noko_workflow::validate::DefaultValidator
                .validate_with_payloads(trusted.definition, &trusted.payloads, &context)
                .map_err(|issues| format!("workflow validation failed: {issues:?}"))?;
            Ok(())
        })
    })
}
async fn launch_instance(
    factory: Arc<RequestExecutionFactory>,
    ctx: Composition,
    config: LocalExecutionConfig,
    overrides: HostOverrides,
    input: (Value, Value),
    cancel: CancellationToken,
    run_id: u64,
) -> Result<(String, String, i32), String> {
    let store = config.store.store.clone();
    let (vars, patches) = input;
    let (execution, name, _) = factory.prepare(&ctx, config, &overrides).await?;
    let (tx, mut rx) = tokio::sync::oneshot::channel();
    let launch = execution.launch_for_serve(
        ExecuteWorkflowInput {
            topic: None,
            workflow_name: name,
            runtime_variables: WorkflowJsonObject::new(vars),
            instance_identity: None,
            node_patch: WorkflowJsonObject::new(patches),
            max_steps: None,
            max_concurrency: None,
            max_loop_iterations: None,
            disable_default_loop_guard: None,
            default_timeout_ms: None,
            bot_id: None,
            stall_recovery: None,
        },
        LaunchControls {
            cancel: Some(cancel),
            session_started: Some(tx),
        },
    );
    tokio::pin!(launch);
    let mut started = None;
    let result = tokio::select! {
        id = &mut rx => {
            if let Ok(id) = id {
                if let Ok(mut state) = lock()
                    && let Some(run) = state.runs.iter_mut().find(|run| run.id == run_id) {
                    run.session = Some(id.clone());
                    run.status = "running".into();
                }
                started = Some(id);
            }
            launch.await
        }
        result = &mut launch => {
            started = rx.try_recv().ok();
            result
        },
    };
    let (session_id, launch_error) = match result {
        Ok(payload) => (payload.session_id, None),
        Err(error) => (
            started.ok_or_else(|| error.message.clone())?,
            Some(error.message),
        ),
    };
    let id = SessionId::new(&session_id).map_err(|e| e.to_string())?;
    let snapshot = store.load(&id).map_err(|e| e.to_string())?;
    if let Some(error) = launch_error
        && matches!(snapshot.status, SessionStatus::Running)
    {
        return Err(error);
    }
    let (status, exit_code) = terminal_status(snapshot.status, snapshot.failure_kind.as_ref());
    Ok((session_id, status.into(), exit_code))
}
fn terminal_status(status: SessionStatus, failure: Option<&FailureKind>) -> (&'static str, i32) {
    match status {
        SessionStatus::Completed => ("completed", 0),
        SessionStatus::Suspended => ("suspended", 5),
        SessionStatus::Failed if failure == Some(&FailureKind::LoopNotConverging) => ("failed", 3),
        SessionStatus::Cancelled => ("cancelled", 1),
        _ => ("failed", 1),
    }
}

fn retain_completed(state: &mut State, instance: &str) {
    let completed = state
        .runs
        .iter()
        .filter(|run| run.instance == instance && !active(run))
        .count();
    let mut remove = completed.saturating_sub(100);
    state.runs.retain(|run| {
        if remove > 0 && run.instance == instance && !active(run) {
            remove -= 1;
            false
        } else {
            true
        }
    });
}

async fn run(
    factory: Arc<RequestExecutionFactory>,
    ctx: Composition,
    def: Definition,
    scope: &str,
    args: &Value,
    server_cancel: &CancellationToken,
    wait_cancel: &CancellationToken,
) -> Result<Value, String> {
    let resolved_env = resolve_environment(&ctx, &def).await?;
    let instance = key(&ctx, &def.identity);
    let vars = {
        let mut vars = def.configuration.default_variables.clone();
        if let Some(extra) = args.get("variables").and_then(Value::as_object) {
            vars.extend(extra.clone());
        }
        Value::Object(vars)
    };
    let working_dir = def
        .configuration
        .working_directory
        .as_ref()
        .map_or_else(|| ctx.cwd.clone(), |p| ctx.cwd.join(p));
    let reference = resolve::classify(&def.workflow_id, None, &ctx.cwd);
    let overrides = HostOverrides {
        env: resolved_env,
        ..Default::default()
    };
    let patches =
        serde_json::to_value(&def.configuration.node_patches).map_err(|e| e.to_string())?;
    let store = LocalSessionStore::open(None, &ctx).map_err(|e| e.to_string())?;
    let config = LocalExecutionConfig {
        sandbox_policy: None,
        working_dir,
        store,
        artifact_root: ctx.app_root.join("artifacts"),
        scenario: None,
        workflow_ref: reference,
        scope: workflow_scope(scope),
    };
    let (run_id, cancel) = {
        let mut s = lock()?;
        if !flag(args, "allowOverlap") && s.runs.iter().any(|r| r.instance == instance && active(r))
        {
            return Err("instance already running".into());
        }
        let cancel = server_cancel.child_token();
        let run_id = s.next_id;
        s.next_id = s.next_id.wrapping_add(1);
        s.runs.push(Run {
            id: run_id,
            reason: None,
            instance: instance.clone(),
            session: None,
            status: "starting".into(),
            cancel: cancel.clone(),
            exit_code: None,
        });
        (run_id, cancel)
    };
    tokio::spawn(async move {
        let result = launch_instance(
            factory,
            ctx,
            config,
            overrides,
            (vars, patches),
            cancel.clone(),
            run_id,
        )
        .await;
        if let Ok(mut s) = lock() {
            let Some(r) = s.runs.iter_mut().find(|run| run.id == run_id) else {
                return;
            };
            match result {
                Ok((id, status, exit_code)) => {
                    r.session = Some(id);
                    r.status = status.to_lowercase();
                    r.exit_code = Some(exit_code);
                }
                Err(e) => {
                    r.status = if cancel.is_cancelled() {
                        "cancelled".into()
                    } else {
                        format!("failed: {e}")
                    };
                }
            }
            retain_completed(&mut s, &instance);
        }
    });
    let wait = flag(args, "wait");
    let interval = Duration::from_secs(
        args.get("pollIntervalSeconds")
            .and_then(Value::as_u64)
            .unwrap_or(1)
            .max(1),
    );
    wait_for(
        if wait {
            args.get("timeoutSeconds")
                .and_then(Value::as_u64)
                .map(Duration::from_secs)
        } else {
            Some(timeout(args))
        },
        interval,
        wait_cancel,
        || {
            let s = lock()?;
            let r = s
                .runs
                .iter()
                .find(|r| r.id == run_id)
                .ok_or("execution record evicted")?;
            if r.status.starts_with("failed:") {
                return Err(r.status.clone());
            }
            if (wait && !active(r)) || (!wait && r.session.is_some()) {
                Ok(Some(response(r)))
            } else {
                Ok(None)
            }
        },
    )
    .await
}
pub(crate) async fn handle_control(
    op: &str,
    args: &Value,
    state: &ServeState,
    cancel: &CancellationToken,
) -> Result<Value, String> {
    let ctx = context(args)?;
    let (def, scope) = definition(&ctx, args)?;
    let instance = key(&ctx, &def.identity);
    match op {
        "environment.status" => environment(&ctx, &def, false, cancel).await,
        "environment.reload" => environment(&ctx, &def, true, cancel).await,
        "instance.run" => {
            run(
                state.execution.clone(),
                ctx,
                def,
                &scope,
                args,
                &state.cancel,
                cancel,
            )
            .await
        }
        "instance.executions" => {
            let s = lock()?;
            let limit = args
                .get("limit")
                .and_then(Value::as_u64)
                .unwrap_or(u64::MAX) as usize;
            Ok(Value::Array(
                s.runs
                    .iter()
                    .rev()
                    .filter(|r| r.instance == instance)
                    .take(limit)
                    .map(response)
                    .collect(),
            ))
        }
        "instance.cancel" => {
            let session = field(args, "session").ok_or("session required")?;
            let run_id = {
                let mut s = lock()?;
                let i = s
                    .runs
                    .iter()
                    .position(|r| r.instance == instance && r.session.as_deref() == Some(session))
                    .ok_or("session not found")?;
                s.runs[i].reason = field(args, "reason").map(str::to_owned);
                s.runs[i].cancel.cancel();
                s.runs[i].id
            };
            if flag(args, "wait") {
                wait_for(
                    args.get("timeoutSeconds")
                        .and_then(Value::as_u64)
                        .map(Duration::from_secs),
                    Duration::from_millis(25),
                    cancel,
                    || {
                        let s = lock()?;
                        let r = s
                            .runs
                            .iter()
                            .find(|r| r.id == run_id)
                            .ok_or("execution record evicted")?;
                        Ok((!active(r)).then(|| response(r)))
                    },
                )
                .await
            } else {
                let s = lock()?;
                Ok(response(
                    s.runs
                        .iter()
                        .find(|r| r.id == run_id)
                        .ok_or("execution record evicted")?,
                ))
            }
        }
        "instance.reload" => {
            if flag(args, "interruptRunning") {
                let mut s = lock()?;
                for r in s
                    .runs
                    .iter_mut()
                    .filter(|r| r.instance == instance && active(r))
                {
                    r.reason = field(args, "reason").map(str::to_owned);
                    r.cancel.cancel();
                }
            }
            if flag(args, "waitIdle") {
                wait_for(
                    args.get("timeoutSeconds")
                        .and_then(Value::as_u64)
                        .map(Duration::from_secs),
                    Duration::from_millis(25),
                    cancel,
                    || {
                        let s = lock()?;
                        Ok(
                            (!s.runs.iter().any(|r| r.instance == instance && active(r)))
                                .then(|| json!({})),
                        )
                    },
                )
                .await?;
            }
            validate(&state.execution, &ctx, &def, &scope, args)?;
            Ok(json!({"identity":def.identity,"reloaded":true}))
        }
        _ => Err("unknown operation".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn instance_run_keys_are_isolated_by_profile() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let ctx = Composition {
            parity_overrides: Default::default(),
            env: Default::default(),
            home: root.join("home"),
            cwd: root.join("work"),
            app_root: root.join("app"),
            executable: root.join("noko"),
        };
        let default = key(&ctx, "same-instance");
        let a = super::super::profile::scope(Some(root.join("a")), async {
            key(&ctx, "same-instance")
        })
        .await;
        let b = super::super::profile::scope(Some(root.join("b")), async {
            key(&ctx, "same-instance")
        })
        .await;
        assert_ne!(default, a);
        assert_ne!(default, b);
        assert_ne!(a, b);
    }

    #[test]
    fn completed_retention_evicts_oldest_past_one_hundred() {
        let mut state = State::default();
        for id in 0..102 {
            state.runs.push(Run {
                id,
                instance: "a".into(),
                reason: None,
                session: None,
                status: "completed".into(),
                cancel: CancellationToken::new(),
                exit_code: Some(0),
            });
        }
        retain_completed(&mut state, "a");
        assert_eq!(state.runs.len(), 100);
        assert_eq!(state.runs.first().unwrap().id, 2);
        assert_eq!(state.runs.last().unwrap().id, 101);
    }

    #[tokio::test]
    async fn wait_honors_poll_interval_and_optional_timeout() {
        let start = Instant::now();
        let mut calls = 0;
        let cancel = CancellationToken::new();
        let result = wait_for(None, Duration::from_millis(35), &cancel, || {
            calls += 1;
            Ok((calls == 2).then(|| json!("done")))
        });
        assert_eq!(result.await.unwrap(), json!("done"));
        assert!(start.elapsed() >= Duration::from_millis(35));
        assert!(
            wait_for(
                Some(Duration::ZERO),
                Duration::from_secs(1),
                &CancellationToken::new(),
                || Ok(None)
            )
            .await
            .is_err()
        );
    }

    #[tokio::test]
    async fn environment_resolution_stops_on_cancellation() {
        use noko_workflow::instance::configuration::{
            Configuration, EnvironmentFormat, EnvironmentResolution, EnvironmentSource,
        };

        let dir = tempfile::tempdir().unwrap();
        let mut ctx = env::capture().unwrap();
        ctx.cwd = dir.path().to_owned();
        let def = Definition {
            identity: "cancel-environment-test".into(),
            workflow_id: "test".into(),
            source_identity: None,
            display_name: None,
            configuration: Configuration {
                environment_resolution: Some(EnvironmentResolution {
                    sources: vec![EnvironmentSource {
                        id: "slow".into(),
                        names: vec![],
                        command: vec![
                            "/bin/sh".into(),
                            "-c".into(),
                            "touch ready; exec sleep 30".into(),
                        ],
                        format: EnvironmentFormat::Json,
                        timeout_seconds: 60.0,
                    }],
                    ..EnvironmentResolution::default()
                }),
                ..Configuration::default()
            },
        };
        let cancel = CancellationToken::new();
        let run = environment(&ctx, &def, true, &cancel);
        let stop = async {
            tokio::time::timeout(Duration::from_secs(5), async {
                while !dir.path().join("ready").exists() {
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
            })
            .await
            .unwrap();
            cancel.cancel();
        };
        let (result, ()) = tokio::join!(run, stop);
        assert_eq!(
            result.unwrap_err(),
            "request cancelled or server shutting down"
        );
    }

    #[test]
    fn snapshot_terminal_status_matches_run_exit_codes() {
        assert_eq!(
            terminal_status(SessionStatus::Completed, None),
            ("completed", 0)
        );
        assert_eq!(
            terminal_status(SessionStatus::Suspended, None),
            ("suspended", 5)
        );
        assert_eq!(
            terminal_status(SessionStatus::Failed, Some(&FailureKind::LoopNotConverging)),
            ("failed", 3)
        );
        assert_eq!(terminal_status(SessionStatus::Failed, None), ("failed", 1));
        assert_eq!(terminal_status(SessionStatus::Running, None), ("failed", 1));
    }
}
