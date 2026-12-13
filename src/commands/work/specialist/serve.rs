use super::execution::{self, SpecialistRunner};
use noko_specialist::{status_reply, store::SqliteSpecialistStore};
use noko_sqlitex::turso::params;
use serde::Deserialize;
use std::{collections::BTreeMap, path::Path};

#[derive(Deserialize)]
struct Scenario {
    #[serde(default = "default_provider")]
    provider: String,
    events: Vec<Event>,
}
fn default_provider() -> String {
    "mock".into()
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Event {
    id: String,
    task_id: String,
    #[serde(default = "default_provider")]
    principal: String,
    #[serde(default)]
    payload: serde_json::Value,
    cursor: String,
}

async fn fixture_pass(
    store: &SqliteSpecialistStore<'_>,
    opts: &BTreeMap<String, String>,
    cwd: &Path,
    runner: &dyn SpecialistRunner,
    cancel: tokio_util::sync::CancellationToken,
) -> Result<serde_json::Value, String> {
    let path = opts.get("mock-scenario").ok_or(
        "serve requires a mock scenario; live specialist transport/runner service is not available",
    )?;
    if !opts.contains_key("once") {
        return Err("mock transport requires --once".into());
    }
    for key in opts.keys() {
        if ![
            "mock-scenario",
            "once",
            "cursor",
            "limit",
            "working-dir",
            "state-root",
            "transport-config",
        ]
        .contains(&key.as_str())
        {
            return Err(format!("--{key} unsupported in mock transport"));
        }
    }
    runner.preflight(cwd)?;
    let scenario_path = cwd.join(path).canonicalize().map_err(|e| e.to_string())?;
    let scenario: Scenario =
        serde_json::from_slice(&std::fs::read(&scenario_path).map_err(|e| e.to_string())?)
            .map_err(|e| e.to_string())?;
    let path_key = scenario_path.to_str().ok_or("scenario path is not UTF-8")?;
    let cursor_key = status_reply::deterministic_id(&[&scenario.provider, path_key]);
    let mut cursor = match opts.get("cursor") {
        Some(value) => Some(value.clone()),
        None => store
            .immediate(|tx| Ok(status_reply::get_cursor_tx(tx, &cursor_key)?))
            .map_err(|e| e.to_string())?,
    };
    let limit = opts
        .get("limit")
        .map(|value| {
            value
                .parse::<usize>()
                .map_err(|_| "invalid --limit".to_string())
        })
        .transpose()?
        .unwrap_or(usize::MAX);
    if let Some(value) = &cursor
        && !scenario.events.iter().any(|event| &event.cursor == value)
    {
        return Err("cursor not found in mock scenario".into());
    }
    let mut past_cursor = cursor.is_none();
    let mut ingested = Vec::new();
    let mut processed = 0;
    for event in &scenario.events {
        if !past_cursor {
            if cursor.as_deref() == Some(event.cursor.as_str()) {
                past_cursor = true;
            }
            continue;
        }
        if processed >= limit {
            break;
        }
        let payload = super::sorted_payload(event.payload.clone());
        let created = store
            .immediate(|tx| {
                let created = store.ingest_request_tx(
                    tx,
                    &event.task_id,
                    &event.principal,
                    payload.as_bytes(),
                    chrono::Utc::now(),
                )?;
                status_reply::enqueue_continuation_tx(tx, &event.id, &event.task_id, &payload)?;
                status_reply::set_cursor_tx(tx, &cursor_key, &event.cursor)?;
                Ok(created)
            })
            .map_err(|e| e.to_string())?;
        if created {
            ingested.push(event.id.clone());
        }
        processed += 1;
        cursor = Some(event.cursor.clone());
    }
    // Only events at or before the durable cursor belong to this poll's scope.
    let mut dispatched = Vec::new();
    let mut delivered = Vec::new();
    for event in &scenario.events {
        if dispatched.len() >= limit {
            break;
        }
        let eligible = store.immediate(|tx| {
            let mut stmt = tx.connection().prepare("SELECT t.state, COALESCE(d.dispatch_id,t.task_id), COALESCE(d.state,'prepared') FROM specialist_tasks t JOIN specialist_continuations c ON c.task_id=t.task_id LEFT JOIN specialist_dispatches d ON d.task_id=t.task_id WHERE t.task_id=?1 AND t.principal=?2 AND c.id=?3")?;
            let mut rows = stmt.query(params![&event.task_id, &event.principal, &event.id])?;
            Ok(match rows.next()? { Some(row) => Some((row.get::<_,String>(0)?, row.get::<_,String>(1)?, row.get::<_,String>(2)?)), None => None })
        }).map_err(|e| e.to_string())?;
        if let Some((state, dispatch_id, dispatch_state)) = eligible {
            if state == "queued" && dispatch_state == "prepared" {
                execution::run_dispatch(store, &dispatch_id, cwd, runner, cancel.clone()).await?;
                dispatched.push(dispatch_id.clone());
            }
            while let Some(head) = store
                .select_outbox_head(&event.task_id, &event.principal, chrono::Utc::now())
                .map_err(|e| e.to_string())?
            {
                let now = chrono::Utc::now();
                let generation = store
                    .begin_delivery(&head, now, now + chrono::Duration::minutes(1))
                    .map_err(|e| e.to_string())?
                    .ok_or("delivery fence rejected")?;
                store
                    .complete_delivery(head.seq, generation)
                    .map_err(|e| e.to_string())?;
                delivered.push(head.event_id.clone());
            }
        }
        if cursor.as_deref() == Some(event.cursor.as_str()) {
            break;
        }
    }
    Ok(
        serde_json::json!({"mode":"durable_supervised_lanes", "continuations":[], "acceptedInbound": ingested, "executed": dispatched, "deliveries": delivered}),
    )
}

pub(super) async fn serve(
    store: &SqliteSpecialistStore<'_>,
    opts: &BTreeMap<String, String>,
    cwd: &Path,
    runner: &dyn SpecialistRunner,
    env: &noko_sandbox::EnvMap,
    home: &Path,
    cancel: tokio_util::sync::CancellationToken,
) -> Result<serde_json::Value, String> {
    let mock = opts.contains_key("mock-scenario");
    let config = opts
        .get("transport-config")
        .map(|path| super::transport::TransportConfig::read(&cwd.join(path)))
        .transpose()
        .map_err(str::to_owned)?;
    if mock && config.as_ref().is_some_and(|c| c.wrike.is_some()) {
        return Err("mock scenario cannot select the production Wrike transport".into());
    }
    let tracker = if let Some(wrike) = config.as_ref().and_then(|c| c.wrike.as_ref()) {
        let config_path = noko_cliargs::config_paths::resolve_config_path(
            env.get("XDG_CONFIG_HOME").map(String::as_str),
            home.to_str(),
        )
        .map(|loc| loc.path)
        .unwrap_or_else(|_| home.join(".config/noko/config.toml"));
        Some(super::tracker::Tracker {
            config: wrike,
            store,
            directory: crate::composition::plugin::binary_directory_at(&config_path)
                .map_err(str::to_owned)?,
            env,
            cancel: cancel.clone(),
        })
    } else {
        None
    };
    let auth = config
        .as_ref()
        .map(|c| c.validate(mock, env))
        .transpose()
        .map_err(str::to_owned)?
        .flatten();
    let now = chrono::Utc::now();
    let holder = format!(
        "{}-{}",
        std::process::id(),
        now.timestamp_nanos_opt().unwrap_or_default()
    );
    let lease = store
        .acquire_lease(
            "noko-specialist",
            &holder,
            now,
            now + chrono::Duration::seconds(5),
        )
        .map_err(|e| e.to_string())?
        .ok_or("specialist service lease is held")?;
    let pass = async {
        if mock {
            fixture_pass(store, opts, cwd, runner, cancel.clone()).await
        } else {
            live_service(
                store,
                opts,
                cwd,
                runner,
                auth.as_ref(),
                tracker
                    .as_ref()
                    .map(|t| t as &dyn super::transport::TrackerTransport),
                (&holder, lease.generation),
                cancel.clone(),
                &super::transport::HttpxTransport::new(cancel.clone()),
            )
            .await
        }
    };
    let result = if opts.contains_key("once") {
        renew_during_pass(store, &holder, lease.generation, pass).await
    } else {
        pass.await
    };
    let release = store
        .release_lease("noko-specialist", &holder, lease.generation)
        .map_err(|e| e.to_string());
    result.and_then(|value| release.map(|_| value))
}

async fn renew_during_pass<T>(
    store: &SqliteSpecialistStore<'_>,
    holder: &str,
    generation: i64,
    pass: impl std::future::Future<Output = Result<T, String>>,
) -> Result<T, String> {
    tokio::pin!(pass);
    let mut tick = tokio::time::interval(std::time::Duration::from_millis(250));
    loop {
        tokio::select! {
            result = &mut pass => return result,
            _ = tick.tick() => {
                let renewed = store.renew_lease("noko-specialist", holder, generation, chrono::Utc::now() + chrono::Duration::seconds(5))
                    .map_err(|_| "specialist serve failed: <redacted>".to_owned())?;
                if !renewed {
                    return Err("specialist serve failed: <redacted>".into());
                }
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn live_service(
    store: &SqliteSpecialistStore<'_>,
    opts: &BTreeMap<String, String>,
    cwd: &Path,
    runner: &dyn SpecialistRunner,
    auth: Option<&super::transport::MatrixAuth>,
    tracker: Option<&dyn super::transport::TrackerTransport>,
    lease: (&str, i64),
    cancel: tokio_util::sync::CancellationToken,
    transport: &dyn super::transport::SpecialistHttpTransport,
) -> Result<serde_json::Value, String> {
    use super::transport::{DeliveryWorker, MatrixDelivery, MatrixIntake};
    let (holder, generation) = lease;
    let lane_cancel = cancel.child_token();
    runner.preflight(cwd)?;
    // Any running launch at service startup lacks an attached monitor in this process.
    store
        .immediate(|tx| {
            tx.connection().execute(
                "UPDATE specialist_dispatches SET state='recovery_required' WHERE state='running'",
                [],
            )?;
            Ok(())
        })
        .map_err(|e| e.to_string())?;
    if let Some(cursor) = opts.get("cursor") {
        store
            .immediate(|tx| {
                status_reply::set_cursor_tx(tx, "matrix", cursor)?;
                Ok(())
            })
            .map_err(|e| e.to_string())?;
    }
    let routing = match (opts.get("workflow"), opts.get("specialist-config")) {
        (Some(workflow), Some(config)) => {
            let config = std::fs::read_to_string(cwd.join(config)).map_err(|e| e.to_string())?;
            let variables: serde_json::Value =
                serde_json::from_str(opts.get("variables").map_or("{}", String::as_str))
                    .map_err(|e| format!("invalid variables JSON: {e}"))?;
            if !variables.is_object() {
                return Err("variables must be an object".into());
            }
            Some(
                serde_json::json!({"workflow": workflow, "specialistConfig":config, "variables":variables}),
            )
        }
        (None, None) if !opts.contains_key("variables") => None,
        _ => return Err("serve routing requires --workflow and --specialist-config".into()),
    };
    // The store has no separate capacity-wait or clarification continuation state.
    // Unrouted persisted work is retried here whenever routing arguments are available.
    let continuation = || -> Result<Vec<String>, String> {
        let Some(routing) = &routing else {
            return Ok(Vec::new());
        };
        store.immediate(|tx| {
            let records = {
                let mut stmt = tx.connection().prepare("SELECT c.id,c.payload FROM specialist_continuations c JOIN specialist_tasks t ON t.task_id=c.task_id WHERE t.state='queued' AND json_valid(c.payload) AND json_extract(c.payload,'$.route')='work' ORDER BY c.id")?;
                stmt.query_map([], |r| Ok((r.get::<_,String>(0)?, r.get::<_,String>(1)?)))?.collect::<Result<Vec<_>,_>>()?
            };
            let mut routed = Vec::new();
            for (id, payload) in records {
                let mut value = routing.clone();
                if let Ok(inbound) = serde_json::from_str::<serde_json::Value>(&payload) { value["body"] = inbound["body"].clone(); }
                tx.connection().execute("UPDATE specialist_continuations SET payload=?2 WHERE id=?1", params![&id, &value.to_string()])?;
                routed.push(id);
            }
            Ok(routed)
        }).map_err(|e| e.to_string())
    };
    let intake = || async {
        let Some(auth) = auth else {
            return Ok::<Vec<String>, String>(Vec::new());
        };
        let mut accepted = Vec::new();
        MatrixIntake { auth, transport }.poll_and_accept(store, |tx, event| {
            let recipient = noko_specialist::transport_store::Recipient { account_id: event.principal.account_id.clone(), actor_id: event.principal.actor_id.clone(), room_id: event.principal.room_id.clone(), thread_id: event.principal.thread_id.clone().unwrap_or_default() };
            let payload = super::sorted_payload(serde_json::json!({"body": event.body, "route":event.route}));
            let created = noko_specialist::transport_store::ingest_principal_request_tx(tx, &event.request_id, &recipient, event.route, &event.source_event_id, payload.as_bytes(), chrono::Utc::now())?;
            if !created { accepted.push(event.source_event_id.clone()); return Ok(()); }
            let principal = status_reply::deterministic_id(&[&recipient.account_id, &recipient.actor_id, &recipient.room_id, &recipient.thread_id]);
            if event.route == "status" {
                let tasks: Vec<_> = status_reply::recent_tasks_tx(tx, &principal, None)?.into_iter().filter(|task| task.task_id != event.request_id && tx.connection().query_row("SELECT route='work' FROM specialist_intake_metadata WHERE task_id=?1", params![&task.task_id], |row| row.get::<_, i64>(0).map(|v| v != 0)).unwrap_or(false)).collect();
                let message = if tasks.is_empty() { "No visible tasks.".to_owned() } else {
                    tasks.iter().map(|task| format!("{}: {}", task.task_id, task.state)).collect::<Vec<_>>().join("\n")
                };
                tx.connection().execute("UPDATE specialist_outbox SET payload=?2,operation='control' WHERE task_id=?1", params![&event.request_id, &serde_json::json!({"message":message}).to_string()])?;
                store.transition_tx(tx, &event.request_id, 0, noko_specialist::store::TaskState::Queued, noko_specialist::store::TaskState::Cancelled, chrono::Utc::now())?;
                tx.connection().execute("DELETE FROM specialist_outbox WHERE task_id=?1 AND seq != (SELECT min(seq) FROM specialist_outbox WHERE task_id=?1)", params![&event.request_id])?;
            } else if event.route == "cancel" {
                let target = event.body.split_whitespace().nth(1);
                let task = target.map(|id| status_reply::recent_tasks_tx(tx, &principal, Some(id))).transpose()?.and_then(|mut tasks| tasks.pop());
                let message = if let Some(task) = task.filter(|task| matches!(task.state.as_str(), "queued" | "running" | "needs_clarification")) {
                    let state = match task.state.as_str() { "queued" => noko_specialist::store::TaskState::Queued, "running" => noko_specialist::store::TaskState::Running, _ => noko_specialist::store::TaskState::NeedsClarification };
                    store.transition_tx(tx, &task.task_id, task.version, state, noko_specialist::store::TaskState::CancelRequested, chrono::Utc::now())?;
                    format!("Cancellation requested for {}.", task.task_id)
                } else { "No visible task was cancelled. Use /cancel <taskId>.".into() };
                tx.connection().execute("UPDATE specialist_outbox SET payload=?2,operation='control' WHERE task_id=?1", params![&event.request_id, &serde_json::json!({"message":message}).to_string()])?;
                store.transition_tx(tx, &event.request_id, 0, noko_specialist::store::TaskState::Queued, noko_specialist::store::TaskState::Cancelled, chrono::Utc::now())?;
                tx.connection().execute("DELETE FROM specialist_outbox WHERE task_id=?1 AND seq != (SELECT min(seq) FROM specialist_outbox WHERE task_id=?1)", params![&event.request_id])?;
            } else {
                status_reply::enqueue_continuation_tx(tx, &event.source_event_id, &event.request_id, &payload)?;

            }
            accepted.push(event.source_event_id.clone());
            Ok(())
        }).await.map_err(|_| "intake failed".to_string())?;
        Ok::<Vec<String>, String>(accepted)
    };
    let execute = || async {
        let ids = store.immediate(|tx| {
            let cancelled = {
                let mut stmt = tx.connection().prepare("SELECT t.task_id,t.version FROM specialist_tasks t LEFT JOIN specialist_dispatches d ON d.task_id=t.task_id WHERE t.state='cancel_requested' AND (d.state IS NULL OR d.state='prepared')")?;
                stmt.query_map([], |r| Ok((r.get::<_,String>(0)?, r.get::<_,i64>(1)?)))?.collect::<Result<Vec<_>,_>>()?
            };
            tx.connection().execute("UPDATE specialist_dispatches SET state='completed' WHERE state='prepared' AND task_id IN (SELECT task_id FROM specialist_tasks WHERE state='cancel_requested')", [])?;
            for (id, version) in cancelled {
                store.transition_tx(tx, &id, version, noko_specialist::store::TaskState::CancelRequested, noko_specialist::store::TaskState::Cancelled, chrono::Utc::now())?;
            }
            let mut stmt = tx.connection().prepare("SELECT COALESCE(d.dispatch_id,t.task_id) FROM specialist_tasks t JOIN specialist_continuations c ON c.task_id=t.task_id LEFT JOIN specialist_dispatches d ON d.task_id=t.task_id WHERE t.state='queued' AND (d.state IS NULL OR d.state='prepared') AND json_valid(c.payload) AND json_type(c.payload, '$.workflow')='text' GROUP BY t.task_id ORDER BY t.task_id")?;
            let ids = stmt.query_map([], |r| r.get::<_,String>(0))?.collect::<Result<Vec<_>,_>>()?;
            Ok(ids)
        }).map_err(|e| e.to_string())?;
        let mut done = Vec::new();
        for id in ids {
            if lane_cancel.is_cancelled() {
                break;
            }
            execution::run_dispatch(store, &id, cwd, runner, lane_cancel.clone()).await?;
            done.push(id);
        }
        Ok::<_, String>(done)
    };
    let deliver = || async {
        let delivered = || {
            store.immediate(|tx| {
            let mut stmt = tx.connection().prepare("SELECT event_id FROM specialist_outbox WHERE state='delivered' ORDER BY seq")?;
            let ids = stmt.query_map([], |r| r.get::<_,String>(0))?.collect::<Result<Vec<_>,_>>()?;
            Ok(ids)
        }).map_err(|e| e.to_string())
        };
        let before = delivered()?;
        let matrix = auth.map(|auth| MatrixDelivery { auth, transport });
        let worker = DeliveryWorker {
            store,
            matrix,
            tracker,
        };
        worker
            .reconcile_uncertain()
            .await
            .map_err(|e| e.to_string())?;
        worker
            .deliver_pending(chrono::Utc::now())
            .await
            .map_err(|e| e.to_string())?;
        Ok::<_, String>(
            delivered()?
                .into_iter()
                .filter(|id| !before.contains(id))
                .collect::<Vec<_>>(),
        )
    };
    if opts.contains_key("once") {
        // Intake precedes continuation routing so newly persisted work can run in this pass.
        let accepted = intake()
            .await
            .map_err(|_| "specialist serve failed: <redacted>")?;
        let continuations = continuation().map_err(|_| "specialist serve failed: <redacted>")?;
        let executed = execute()
            .await
            .map_err(|_| "specialist serve failed: <redacted>")?;
        let deliveries = deliver()
            .await
            .map_err(|_| "specialist serve failed: <redacted>")?;
        return Ok(
            serde_json::json!({"mode":"durable_supervised_lanes","continuations":continuations,"acceptedInbound":accepted,"executed":executed,"deliveries":deliveries}),
        );
    }
    let continuation_lane = interval_lane(
        &lane_cancel,
        std::time::Duration::from_millis(100),
        || async { continuation().map(|_| ()) },
    );
    let intake_lane = interval_lane(
        &lane_cancel,
        std::time::Duration::from_millis(250),
        || async { intake().await.map(|_| ()) },
    );
    let execution_lane = interval_lane(
        &lane_cancel,
        std::time::Duration::from_millis(100),
        || async { execute().await.map(|_| ()) },
    );
    let delivery_lane = interval_lane(
        &lane_cancel,
        std::time::Duration::from_millis(250),
        || async { deliver().await.map(|_| ()) },
    );
    let renewal_lane = interval_lane(
        &lane_cancel,
        std::time::Duration::from_millis(250),
        || async {
            if !store
                .renew_lease(
                    "noko-specialist",
                    holder,
                    generation,
                    chrono::Utc::now() + chrono::Duration::seconds(5),
                )
                .map_err(|e| e.to_string())?
            {
                return Err("lease lost".to_string());
            }
            Ok(())
        },
    );
    let (continuation, intake, execution, delivery, renewal) = tokio::join!(
        supervise_lane(&lane_cancel, continuation_lane),
        supervise_lane(&lane_cancel, intake_lane),
        supervise_lane(&lane_cancel, execution_lane),
        supervise_lane(&lane_cancel, delivery_lane),
        supervise_lane(&lane_cancel, renewal_lane)
    );
    if cancel.is_cancelled() {
        return Ok(serde_json::json!({"mode":"durable_supervised_lanes"}));
    }
    for result in [continuation, intake, execution, delivery, renewal] {
        result.map_err(|_| "specialist serve failed: <redacted>".to_string())?;
    }
    Ok(serde_json::json!({"mode":"durable_supervised_lanes"}))
}

async fn interval_lane<F, Fut>(
    cancel: &tokio_util::sync::CancellationToken,
    period: std::time::Duration,
    mut tick_body: F,
) -> Result<(), String>
where
    F: FnMut() -> Fut,
    Fut: std::future::Future<Output = Result<(), String>>,
{
    let mut tick = tokio::time::interval(period);
    loop {
        tokio::select! { biased; () = cancel.cancelled() => return Ok(()), _ = tick.tick() => {} }
        tick_body().await?;
    }
}

async fn supervise_lane(
    cancel: &tokio_util::sync::CancellationToken,
    lane: impl std::future::Future<Output = Result<(), String>>,
) -> Result<(), String> {
    let result = lane.await;
    if result.is_err() {
        cancel.cancel();
    }
    result
}

#[cfg(test)]
mod tests;
