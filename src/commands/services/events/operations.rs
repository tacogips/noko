//! Reply listings use the session store, and receipt-log IDs match inbound receipt IDs.
use super::Command;
use crate::composition::{
    Composition, events_dispatch::LocalEventDispatcher, session_store::LocalSessionStore,
};
use noko_events::{
    EventConfig, EventDispatcher, EventEnvelope, EventReceipt, EventSourceSpec,
    receipts::ReceiptLog,
    validate::{self, ValidatedConfig},
};
use noko_registry::catalog::WorkflowScope;
use serde_json::{Value, json};
use std::{
    path::{Path, PathBuf},
    sync::{
        Arc, OnceLock,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

fn root(cmd: &Command, ctx: &Composition) -> PathBuf {
    cmd.option("event-root")
        .map_or_else(|| ctx.cwd.join(".noko/events"), |v| ctx.cwd.join(v))
}
fn config(path: &Path) -> Result<ValidatedConfig, Vec<String>> {
    let bytes = std::fs::read(path.join("events.json"))
        .map_err(|e| vec![format!("cannot read event configuration: {e}")])?;
    let mut value: EventConfig = serde_json::from_slice(&bytes)
        .map_err(|e| vec![format!("invalid event configuration: {e}")])?;
    value.event_root = Some(path.to_path_buf());
    validate::validate(value).map_err(|errors| errors.into_iter().map(|e| e.message).collect())
}
fn dispatcher(
    cmd: &Command,
    ctx: &Composition,
    cfg: &ValidatedConfig,
    allow_reply: bool,
) -> Result<LocalEventDispatcher, String> {
    let persona_grants =
        crate::composition::events_dispatch::persona_grants::load(&ctx.home, &Default::default())
            .map_err(str::to_owned)?;
    let path = |key| cmd.option(key).map(|p| ctx.cwd.join(p));
    Ok(LocalEventDispatcher {
        persona_grants,
        ctx: Arc::new(Composition {
            parity_overrides: Default::default(),
            env: ctx.env.clone(),
            home: ctx.home.clone(),
            cwd: ctx.cwd.clone(),
            app_root: ctx.app_root.clone(),
            executable: ctx.executable.clone(),
        }),
        sources: cfg.0.sources.clone(),
        definition_dir: path("workflow-definition-dir"),
        session_store: path("session-store"),
        artifact_root: path("artifact-root"),
        scenario: path("mock-scenario"),
        scope: match cmd.option("scope") {
            Some("project") => WorkflowScope::Project,
            Some("user") => WorkflowScope::User,
            _ => WorkflowScope::Auto,
        },
        read_only: cmd.flag("dry-run") || cmd.flag("read-only"),
        allow_reply,
        replay_nonce: None,
        serve_plugins: Arc::new(OnceLock::new()),
        reply_environment: std::sync::RwLock::new(Default::default()),
    })
}
fn log(root: &Path) -> Result<ReceiptLog, String> {
    ReceiptLog::open(root, "receipts.jsonl").map_err(|e| e.to_string())
}
fn limit(cmd: &Command) -> usize {
    cmd.option("limit")
        .and_then(|s| s.parse().ok())
        .unwrap_or(100)
}
fn value<T: serde::Serialize>(item: &T) -> Result<Value, String> {
    serde_json::to_value(item).map_err(|e| e.to_string())
}
fn unique_id() -> String {
    format!(
        "evt-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos()
    )
}

pub(super) async fn run(
    cmd: &Command,
    ctx: &Composition,
    cancel: CancellationToken,
) -> Result<(Value, bool), String> {
    let root = root(cmd, ctx);
    if cmd.op == "validate" {
        return Ok(match config(&root) {
            Ok(cfg) => {
                let scope = match cmd.option("scope") {
                    Some("project") => WorkflowScope::Project,
                    Some("user") => WorkflowScope::User,
                    _ => WorkflowScope::Auto,
                };
                let dir = cmd.option("workflow-definition-dir").map(Path::new);
                let errors: Vec<String> = cfg
                    .0
                    .rules
                    .iter()
                    .filter_map(|rule| {
                        let reference = crate::composition::execution::resolve::classify(
                            &rule.workflow,
                            dir,
                            &ctx.cwd,
                        );
                        crate::composition::execution::resolve::resolve(
                            reference,
                            &ctx.cwd,
                            &ctx.app_root,
                            scope,
                        )
                        .err()
                        .map(|error| format!("rule {}: {error}", rule.id))
                    })
                    .collect();
                let success = errors.is_empty();
                (json!({"diagnostics":errors}), success)
            }
            Err(errors) => (json!({"diagnostics":errors}), false),
        });
    }
    if cmd.op == "list" {
        if !root.join("receipts.jsonl").exists() {
            return Ok((json!([]), true));
        }
        let mut rows = log(&root)?.read_all().map_err(|e| e.to_string())?;
        if let Some(status) = cmd.option("status") {
            rows.retain(|r| match &r.outcome {
                noko_events::DispatchOutcome::Dispatched { .. } => status == "dispatched",
                noko_events::DispatchOutcome::Skipped { .. } => status == "skipped",
                noko_events::DispatchOutcome::Failed { .. } => status == "failed",
            });
        }
        rows.reverse();
        rows.truncate(limit(cmd));
        return Ok((value(&rows)?, true));
    }
    if cmd.op == "replies" {
        let path = cmd.option("session-store").map(Path::new);
        let store = LocalSessionStore::open(path, ctx).map_err(|e| e.to_string())?;
        let rows = store
            .store
            .list_inbound_receipts(limit(cmd) as u32)
            .map_err(|e| e.to_string())?;
        return Ok((Value::Array(rows.into_iter().map(|r| json!({"receipt":r.receipt,"session_id":r.session_id,"state":r.state,"created_at":r.created_at,"delivered_at":r.delivered_at,"terminal_at":r.terminal_at})).collect()), true));
    }
    let cfg = config(&root).map_err(|e| e.join("; "))?;
    match cmd.op.as_str() {
        "emit" => {
            let source = cmd.identity.as_deref().unwrap_or_default();
            if !cfg.0.sources.iter().any(|s| s.id() == source) {
                return Err("source not found".into());
            }
            let file = cmd
                .option("event-file")
                .or_else(|| cmd.option("file"))
                .ok_or("--event-file is required")?;
            let payload: Value = serde_json::from_slice(
                &std::fs::read(ctx.cwd.join(file)).map_err(|e| e.to_string())?,
            )
            .map_err(|e| e.to_string())?;
            let payload_event_id = payload
                .get("eventId")
                .and_then(Value::as_str)
                .filter(|id| !id.is_empty())
                .map(str::to_owned);
            let envelope =
                serde_json::from_value::<EventEnvelope>(payload.clone()).unwrap_or_else(|_| {
                    EventEnvelope {
                        source_id: source.into(),
                        event_id: payload_event_id.unwrap_or_else(unique_id),
                        payload,
                        occurred_at: chrono::Utc::now().timestamp(),
                    }
                });
            if envelope.source_id != source {
                return Err("event source does not match".into());
            }
            validate::validate_envelope(&envelope).map_err(|e| e.message)?;
            let dispatch = dispatcher(cmd, ctx, &cfg, false)?;
            let previous = if root.join("receipts.jsonl").exists() {
                log(&root)?.read_all().map_err(|e| e.to_string())?
            } else {
                Vec::new()
            };
            let mut receipts = Vec::new();
            for rule in cfg.0.rules.iter().filter(|r| r.source == source) {
                if let Some(receipt) = previous.iter().find(|receipt| {
                    receipt.envelope.source_id == source
                        && receipt.event_id == envelope.event_id
                        && receipt.rule_id == rule.id
                }) {
                    let mut item = value(receipt)?;
                    item["duplicate"] = json!(true);
                    receipts.push(item);
                    continue;
                }
                let outcome = dispatch
                    .dispatch(&envelope, rule)
                    .await
                    .map_err(|e| e.to_string())?;
                let receipt = EventReceipt {
                    receipt_id: dispatch.receipt_id(&envelope, rule),
                    event_id: envelope.event_id.clone(),
                    envelope: envelope.clone(),
                    rule_id: rule.id.clone(),
                    outcome,
                };
                log(&root)?.append(&receipt).map_err(|e| e.to_string())?;
                let mut item = value(&receipt)?;
                item["duplicate"] = json!(false);
                receipts.push(item);
            }
            Ok((value(&receipts)?, true))
        }
        "replay" => {
            let log = log(&root)?;
            let mut dispatch = dispatcher(cmd, ctx, &cfg, false)?;
            if !cmd.flag("read-only") {
                use ring::rand::SecureRandom;
                let mut nonce = [0; 16];
                ring::rand::SystemRandom::new()
                    .fill(&mut nonce)
                    .map_err(|_| "cannot generate replay receipt id")?;
                dispatch.replay_nonce = Some(nonce);
            }
            let receipt = noko_events::replay::replay(
                &log,
                cmd.identity.as_deref().unwrap_or_default(),
                cmd.flag("read-only"),
                &dispatch,
                &cfg.0.rules,
            )
            .await
            .map_err(|e| e.to_string())?;
            let mut result = value(&receipt)?;
            result["replayed"] = json!(!cmd.flag("read-only"));
            result["original_receipt_id"] = json!(cmd.identity);
            Ok((result, true))
        }
        "schedules list" | "schedules inspect" | "schedules cancel" => schedules(cmd, &root, cfg),
        "serve" => serve(cmd, ctx, root, cfg, cancel).await,
        _ => Err("unknown events operation".into()),
    }
}

fn schedules(
    cmd: &Command,
    root: &Path,
    mut cfg: ValidatedConfig,
) -> Result<(Value, bool), String> {
    let id = cmd.identity.as_deref();
    if cmd.op == "schedules cancel" {
        let source = cfg.0.sources.iter_mut().find(|s| matches!(s, EventSourceSpec::Cron { id: source_id, .. } if Some(source_id.as_str()) == id)).ok_or("schedule not found")?;
        if let EventSourceSpec::Cron { paused, .. } = source {
            *paused = true;
        }
        let mut tmp = tempfile::NamedTempFile::new_in(root).map_err(|e| e.to_string())?;
        let bytes = std::fs::read(root.join("events.json")).map_err(|e| e.to_string())?;
        let mut original: Value = serde_json::from_slice(&bytes).map_err(|e| e.to_string())?;
        let source = original
            .get_mut("sources")
            .and_then(Value::as_array_mut)
            .and_then(|sources| {
                sources.iter_mut().find(|source| {
                    source.get("kind").and_then(Value::as_str) == Some("cron")
                        && source.get("id").and_then(Value::as_str) == id
                })
            })
            .ok_or("schedule not found")?;
        source
            .as_object_mut()
            .ok_or("invalid schedule")?
            .insert("paused".into(), Value::Bool(true));
        original.sort_all_objects();
        serde_json::to_writer_pretty(&mut tmp, &original).map_err(|e| e.to_string())?;
        tmp.as_file().sync_all().map_err(|e| e.to_string())?;
        tmp.persist(root.join("events.json"))
            .map_err(|e| e.to_string())?;
    }
    let rows: Vec<_> = cfg
        .0
        .sources
        .iter()
        .filter(|s| matches!(s, EventSourceSpec::Cron { .. }) && id.is_none_or(|id| s.id() == id))
        .collect();
    if id.is_some() && rows.is_empty() {
        return Err("schedule not found".into());
    }
    let rows: Vec<Value> = rows.into_iter().map(schedule_value).collect();
    if id.is_some() {
        Ok((rows[0].clone(), true))
    } else {
        Ok((Value::Array(rows), true))
    }
}

fn schedule_value(source: &EventSourceSpec) -> Value {
    let mut value = serde_json::to_value(source).unwrap_or(Value::Null);
    if let EventSourceSpec::Cron {
        schedule, paused, ..
    } = source
    {
        let next = if *paused {
            None
        } else {
            next_occurrence(schedule)
        };
        if let Some(object) = value.as_object_mut() {
            object.insert("next_fire_time".into(), json!(next));
        }
    }
    value
}
fn next_occurrence(expression: &str) -> Option<chrono::DateTime<chrono::Utc>> {
    let schedule = noko_cron::Schedule::parse(expression).ok()?;
    let now = chrono::Utc::now();
    let start = now.timestamp();
    let search = |timestamp: i64| {
        schedule.previous_occurrence(
            chrono::DateTime::from_timestamp(timestamp.checked_add(1)?, 0)?,
            chrono_tz::UTC,
        )
    };
    let mut distance = 1_i64;
    let horizon = 10_i64 * 366 * 24 * 60 * 60;
    while distance <= horizon && search(start.checked_add(distance)?).is_none_or(|t| t <= now) {
        distance = distance.saturating_mul(2);
    }
    if distance > horizon {
        distance = horizon;
        if search(start.checked_add(distance)?).is_none_or(|t| t <= now) {
            return None;
        }
    }
    let mut lo = start + 1;
    let mut hi = start.checked_add(distance)?;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        if search(mid).is_some_and(|t| t > now) {
            hi = mid;
        } else {
            lo = mid + 1;
        }
    }
    chrono::DateTime::from_timestamp(lo, 0)
}

struct Limited {
    inner: LocalEventDispatcher,
    remaining: AtomicUsize,
    cancel: CancellationToken,
}
impl EventDispatcher for Limited {
    fn set_environment(&self, values: &std::collections::BTreeMap<String, Option<String>>) {
        self.inner.set_environment(values);
    }
    fn suppressed(&self) {
        if self
            .remaining
            .try_update(Ordering::SeqCst, Ordering::SeqCst, |n| n.checked_sub(1))
            == Ok(1)
        {
            self.cancel.cancel();
        }
    }

    fn receipt_id(&self, envelope: &EventEnvelope, rule: &noko_events::EventRule) -> String {
        self.inner.receipt_id(envelope, rule)
    }

    fn dispatch<'a>(
        &'a self,
        envelope: &'a EventEnvelope,
        rule: &'a noko_events::EventRule,
    ) -> noko_events::DispatchFuture<'a> {
        Box::pin(async move {
            let result = self.inner.dispatch(envelope, rule).await;
            self.suppressed();
            result
        })
    }
}
async fn serve(
    cmd: &Command,
    ctx: &Composition,
    _root: PathBuf,
    mut cfg: ValidatedConfig,
    cancel: CancellationToken,
) -> Result<(Value, bool), String> {
    cfg.0.read_only = cmd.flag("read-only") || cmd.flag("dry-run");
    let inner = dispatcher(cmd, ctx, &cfg, true)?;
    let serve_plugins = inner.serve_plugins.clone();
    let dispatcher: Arc<dyn EventDispatcher> = if cmd.option("limit").is_some() {
        Arc::new(Limited {
            inner,
            remaining: AtomicUsize::new(limit(cmd)),
            cancel: cancel.clone(),
        })
    } else {
        Arc::new(inner)
    };
    let stdin = match cmd.option("runtime-environment-channel") {
        None => false,
        Some("stdin") => true,
        _ => return Err("invalid runtime environment channel".into()),
    };
    // The HTTP application's execution services require a writable store even when
    // event dispatch is suppressed. Keep that incidental state out of the user's
    // session store for the lifetime of this read-only listener.
    let temporary_store = if cfg.0.read_only {
        let mut builder = tempfile::Builder::new();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            builder.permissions(std::fs::Permissions::from_mode(0o700));
        }
        Some(builder.tempdir().map_err(|e| e.to_string())?)
    } else {
        None
    };
    let options = crate::composition::serve::ServeOptions {
        port: 0,
        session_store: temporary_store
            .as_ref()
            .map(|dir| dir.path().canonicalize())
            .transpose()
            .map_err(|e| e.to_string())?
            .or_else(|| cmd.option("session-store").map(PathBuf::from)),
        working_dir: Some(ctx.cwd.clone()),
        events: Some((cfg, dispatcher)),
        event_serve_plugins: Some(serve_plugins),
        event_runtime_environment: runtime_environment(cmd, ctx)?,
        event_runtime_stdin: stdin,
        ..Default::default()
    };
    crate::composition::serve::run(ctx, options, cancel).await?;
    Ok((json!({"stopped":true}), true))
}

fn runtime_environment(
    cmd: &Command,
    ctx: &Composition,
) -> Result<std::collections::BTreeMap<String, String>, String> {
    let Some(path) = cmd.option("runtime-environment-file") else {
        return Ok(Default::default());
    };
    let bytes =
        std::fs::read(ctx.cwd.join(path)).map_err(|_| "cannot read runtime environment file")?;
    if bytes.len() > 1024 * 1024 {
        return Err("runtime environment file exceeds limit".into());
    }
    let text = std::str::from_utf8(&bytes).map_err(|_| "invalid runtime environment file")?;
    let values: std::collections::BTreeMap<String, String> = if text.trim_start().starts_with('{') {
        serde_json::from_str(text).map_err(|_| "invalid runtime environment file")?
    } else {
        let mut values = std::collections::BTreeMap::new();
        for line in text
            .lines()
            .map(str::trim)
            .filter(|line| !line.is_empty() && !line.starts_with('#'))
        {
            let (name, value) = line
                .split_once('=')
                .ok_or("invalid runtime environment file")?;
            if values.insert(name.to_owned(), value.to_owned()).is_some() {
                return Err("duplicate runtime environment name".into());
            }
        }
        values
    };
    if values.len() > 4096
        || values.iter().any(|(name, value)| {
            name.is_empty() || name.contains(['=', '\0']) || value.contains('\0')
        })
    {
        return Err("invalid runtime environment file".into());
    }
    Ok(values)
}
