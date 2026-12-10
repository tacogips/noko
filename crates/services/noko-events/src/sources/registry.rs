//! Central source factory and runtime extension point.
use crate::{
    DispatchOutcome, EventDispatcher, EventEnvelope, EventError, EventReceipt, EventRule,
    EventSourceSpec,
    sources::{cron::CronOverlap, file_change::FileSnapshot},
    validate::validate_envelope,
};
use std::{future::Future, path::PathBuf, pin::Pin, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

/// Dependencies shared by all source implementations. Paths are relative to this root.
#[derive(Clone)]
pub struct SourceDeps {
    pub event_root: PathBuf,
    pub receipts: Option<Arc<crate::receipts::ReceiptLog>>,
    pub read_only: bool,
    pub event_plugins: Option<Arc<noko_plugin::launcher::EventPluginHost>>,
}
pub trait EventSource: Send + Sync {
    fn run(
        self: Arc<Self>,
        rules: Vec<EventRule>,
        dispatcher: Arc<dyn EventDispatcher>,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<(), EventError>> + Send>>;
}
struct BuiltinSource {
    spec: EventSourceSpec,
    deps: SourceDeps,
    environment: Option<Arc<std::collections::BTreeMap<String, Option<String>>>>,
}
impl EventSource for BuiltinSource {
    fn run(
        self: Arc<Self>,
        rules: Vec<EventRule>,
        dispatcher: Arc<dyn EventDispatcher>,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<(), EventError>> + Send>> {
        let spec = self.spec.clone();
        let deps = self.deps.clone();
        let environment = self.environment.clone();
        Box::pin(
            async move { run_source(spec, deps, rules, dispatcher, cancel, environment).await },
        )
    }
}
pub fn build(spec: &EventSourceSpec, deps: SourceDeps) -> Result<Arc<dyn EventSource>, EventError> {
    build_with_environment(spec, deps, None)
}
pub fn build_with_environment(
    spec: &EventSourceSpec,
    mut deps: SourceDeps,
    environment: Option<Arc<std::collections::BTreeMap<String, Option<String>>>>,
) -> Result<Arc<dyn EventSource>, EventError> {
    if !deps.event_root.is_absolute() {
        return Err(EventError::Invalid("event root must be absolute".into()));
    }
    if deps.receipts.is_none() {
        deps.receipts = Some(Arc::new(crate::receipts::ReceiptLog::open(
            &deps.event_root,
            "receipts.jsonl",
        )?));
    }
    if let EventSourceSpec::Webhooky {
        id,
        fetch_uuid,
        plugin,
        hook,
        env,
        network,
        include_fetched,
        ..
    } = spec
    {
        let host = deps
            .event_plugins
            .clone()
            .ok_or_else(|| EventError::Invalid("webhooky plugin unavailable".into()))?;
        let plugin =
            noko_plugin::manifest::PluginId::parse(plugin.as_deref().unwrap_or("webhooky"))
                .map_err(|_| EventError::Invalid("invalid webhooky plugin".into()))?;
        let values = resolve_webhooky_environment(env.as_deref().unwrap_or(&[]), &environment);
        return Ok(Arc::new(super::webhooky_stream::WebhookySource {
            id: id.clone(),
            fetch_uuid: fetch_uuid.clone(),
            plugin,
            hook: hook.clone().unwrap_or_else(|| "relay".into()),
            environment: values,
            network: network.unwrap_or(true),
            include_fetched: *include_fetched,
            read_only: deps.read_only,
            runner: Arc::new(host),
            receipts: deps.receipts,
            event_root: Some(deps.event_root),
        }));
    }
    match spec {
        EventSourceSpec::Cron { .. } => {}
        EventSourceSpec::Telegram { cursor_path, .. }
        | EventSourceSpec::Discord { cursor_path, .. }
        | EventSourceSpec::Slack { cursor_path, .. }
        | EventSourceSpec::Matrix { cursor_path, .. } => {
            if !noko_fsafe::valid_rel(cursor_path) {
                return Err(EventError::Invalid("invalid cursor path".into()));
            }
        }
        EventSourceSpec::FileChange { path, .. } => {
            let root = noko_fsafe::Root::open(&deps.event_root, true, None)?;
            root.open_dir(path)?;
        }
        _ => return Err(EventError::Invalid("unsupported source kind".into())),
    }
    Ok(Arc::new(BuiltinSource {
        spec: spec.clone(),
        deps,
        environment,
    }))
}
async fn run_source(
    spec: EventSourceSpec,
    deps: SourceDeps,
    rules: Vec<EventRule>,
    dispatcher: Arc<dyn EventDispatcher>,
    cancel: CancellationToken,
    environment: Option<Arc<std::collections::BTreeMap<String, Option<String>>>>,
) -> Result<(), EventError> {
    match spec {
        spec @ (EventSourceSpec::Telegram { .. }
        | EventSourceSpec::Discord { .. }
        | EventSourceSpec::Slack { .. }) => {
            run_chat(spec, deps, rules, dispatcher, cancel, environment).await
        }
        EventSourceSpec::Matrix {
            id,
            base_url,
            token_env,
            cursor_path,
            ..
        } => {
            run_matrix(
                id,
                base_url,
                token_env,
                cursor_path,
                deps,
                rules,
                dispatcher,
                cancel,
                environment,
            )
            .await
        }
        EventSourceSpec::Cron {
            id,
            schedule,
            overlap_policy,
            ..
        } => {
            run_cron(
                id,
                &schedule,
                overlap_policy,
                rules,
                dispatcher,
                cancel,
                deps,
            )
            .await
        }
        EventSourceSpec::FileChange { id, path, .. } => {
            let mut interval = tokio::time::interval(Duration::from_secs(1));
            interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            let mut snapshot = FileSnapshot::new(10_000);
            loop {
                tokio::select! { () = cancel.cancelled() => return Ok(()), _ = interval.tick() => {} }
                let event_root = deps.event_root.clone();
                let source_path = path.clone();
                let token = cancel.clone();
                let result = tokio::task::spawn_blocking(move || {
                    let result = noko_fsafe::Root::open(&event_root, true, None)
                        .and_then(|root| root.open_dir(&source_path))
                        .map_err(EventError::from)
                        .and_then(|root| {
                            snapshot.poll_root_cancellable(&root, || token.is_cancelled())
                        });
                    (snapshot, result)
                })
                .await;
                let result = match result {
                    Ok(result) => result,
                    Err(error) => {
                        eprintln!("file poll task failed: {error}");
                        snapshot = FileSnapshot::new(10_000);
                        continue;
                    }
                };
                snapshot = result.0;
                if cancel.is_cancelled() {
                    return Ok(());
                }
                let paths = match result.1 {
                    Ok(paths) => paths,
                    Err(error) => {
                        eprintln!("file-change poll failed: {error}");
                        continue;
                    }
                };
                for path in paths {
                    let envelope = envelope(&id, serde_json::json!({"path": path}));
                    if let Err(error) = validate_envelope(&envelope) {
                        eprintln!("invalid file-change event: {}", error.message);
                        continue;
                    }
                    for rule in &rules {
                        if deps.read_only {
                            dispatcher.suppressed();
                            continue;
                        }
                        tokio::select! { () = cancel.cancelled() => return Ok(()), result = dispatcher.dispatch(&envelope, rule) => { record_outcome(result, &envelope, rule, &deps, dispatcher.as_ref()); } }
                    }
                }
            }
        }
        _ => Err(EventError::Invalid("unsupported source kind".into())),
    }
}
#[allow(clippy::too_many_arguments)]
async fn run_matrix(
    id: String,
    base_url: String,
    token_env: String,
    path: String,
    deps: SourceDeps,
    rules: Vec<EventRule>,
    dispatcher: Arc<dyn EventDispatcher>,
    cancel: CancellationToken,
    environment: Option<Arc<std::collections::BTreeMap<String, Option<String>>>>,
) -> Result<(), EventError> {
    let token = get_env(&token_env, &environment)
        .ok_or_else(|| EventError::Invalid("Matrix source configuration unavailable".into()))?;
    let poller =
        crate::sources::matrix::MatrixPoller::new(&base_url, noko_chat::SecretString::new(token))?;
    let mut read_only_since = if deps.read_only {
        let store = crate::cursors::CursorStore::open(&deps.event_root)?;
        match store.read(&path) {
            Ok(bytes) => Some(
                serde_json::from_slice::<MatrixPending>(&bytes)
                    .map(|state| state.since)
                    .unwrap_or(
                        String::from_utf8(bytes)
                            .map_err(|_| EventError::Invalid("invalid Matrix cursor".into()))?,
                    ),
            ),
            Err(EventError::Filesystem(noko_fsafe::FsafeError::Io { source, .. }))
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                None
            }
            Err(error) => return Err(error),
        }
    } else {
        None
    };
    let mut interval = tokio::time::interval(Duration::from_secs(1));
    loop {
        tokio::select! { () = cancel.cancelled() => return Ok(()), _ = interval.tick() => {} }
        if deps.read_only {
            match poller.poll(read_only_since.as_deref(), &cancel).await {
                Ok((payload, next)) => {
                    if read_only_since.is_some() {
                        dispatch_matrix_events(
                            &id,
                            &next,
                            &payload,
                            &rules,
                            dispatcher.as_ref(),
                            &deps,
                            &cancel,
                        )
                        .await?;
                    }
                    read_only_since = Some(next);
                }
                Err(_) if cancel.is_cancelled() => return Ok(()),
                Err(_) => eprintln!("Matrix source poll failed"),
            }
            continue;
        }
        match matrix_poll_and_commit(
            &poller,
            &id,
            &path,
            &deps,
            &rules,
            dispatcher.as_ref(),
            &cancel,
        )
        .await
        {
            Ok(false) => return Ok(()),
            Ok(true) => {}
            Err(_) if cancel.is_cancelled() => return Ok(()),
            Err(error) => {
                eprintln!("Matrix source poll failed: {error}");
            }
        }
    }
}

// An in-flight batch is kept with its settled dispatch count. A resumed source
// replays this exact batch, even if a subsequent sync would return different data.
#[derive(serde::Serialize, serde::Deserialize)]
struct MatrixPending {
    matrix_pending_version: u8,
    since: String,
    next: String,
    payload: serde_json::Value,
    completed: usize,
}

/// Poll one production Matrix batch, persisting settled dispatches before the next one.
#[allow(clippy::too_many_arguments)]
pub async fn matrix_poll_and_commit(
    poller: &dyn crate::sources::matrix::MatrixTransport,
    id: &str,
    path: &str,
    deps: &SourceDeps,
    rules: &[EventRule],
    dispatcher: &dyn EventDispatcher,
    cancel: &CancellationToken,
) -> Result<bool, EventError> {
    let store = crate::cursors::CursorStore::open(&deps.event_root)?;
    let stored = match store.read(path) {
        Ok(bytes) => Some(bytes),
        Err(EventError::Filesystem(noko_fsafe::FsafeError::Io { source, .. }))
            if source.kind() == std::io::ErrorKind::NotFound =>
        {
            None
        }
        Err(error) => return Err(error),
    };
    let pending = stored
        .as_deref()
        .and_then(|bytes| serde_json::from_slice::<MatrixPending>(bytes).ok())
        .filter(|state| state.matrix_pending_version == 1);
    let mut batch = if let Some(pending) = pending {
        pending
    } else {
        let since = stored
            .map(String::from_utf8)
            .transpose()
            .map_err(|_| EventError::Invalid("invalid Matrix cursor".into()))?;
        let (payload, next) = poller.sync(since.as_deref(), cancel).await?;
        // The first sync establishes a baseline; its timeline is historical.
        if since.is_none() {
            if !deps.read_only {
                store.write(path, next.as_bytes())?;
            }
            return Ok(true);
        }
        MatrixPending {
            matrix_pending_version: 1,
            since: since.unwrap_or_default(),
            next,
            payload,
            completed: 0,
        }
    };
    if !deps.read_only {
        let encoded = serde_json::to_vec(&batch)
            .map_err(|_| EventError::Invalid("invalid Matrix batch".into()))?;
        store.write(path, &encoded)?;
    }
    let mut index = 0;
    for event in matrix_events(id, &batch.next, &batch.payload) {
        if validate_envelope(&event).is_err() {
            continue;
        }
        if deps.read_only {
            for _ in rules {
                dispatcher.suppressed();
            }
        } else {
            for rule in rules {
                if index < batch.completed {
                    index += 1;
                    continue;
                }
                tokio::select! {
                    biased;
                    () = cancel.cancelled() => return Ok(false),
                    result = dispatcher.dispatch(&event, rule) => record_outcome(result, &event, rule, deps, dispatcher),
                }
                index += 1;
                batch.completed = index;
                let encoded = serde_json::to_vec(&batch)
                    .map_err(|_| EventError::Invalid("invalid Matrix batch".into()))?;
                store.write(path, &encoded)?;
            }
        }
    }
    if cancel.is_cancelled() {
        return Ok(false);
    }
    if !deps.read_only {
        store.write(path, batch.next.as_bytes())?;
    }
    Ok(true)
}

/// Dispatch a sync batch, reporting cancellation before all dispatches settle.
#[allow(clippy::too_many_arguments)]
pub async fn dispatch_matrix_events(
    id: &str,
    next: &str,
    payload: &serde_json::Value,
    rules: &[EventRule],
    dispatcher: &dyn EventDispatcher,
    deps: &SourceDeps,
    cancel: &CancellationToken,
) -> Result<bool, EventError> {
    for event in matrix_events(id, next, payload) {
        if validate_envelope(&event).is_err() {
            continue;
        }
        if deps.read_only {
            for _ in rules {
                dispatcher.suppressed();
            }
        } else {
            for rule in rules {
                tokio::select! { biased; () = cancel.cancelled() => return Ok(false), result = dispatcher.dispatch(&event, rule) => record_outcome(result, &event, rule, deps, dispatcher) }
            }
        }
    }
    Ok(!cancel.is_cancelled())
}

/// Convert room timeline entries into individual envelopes associated with the sync cursor.
pub fn matrix_events(id: &str, next: &str, payload: &serde_json::Value) -> Vec<EventEnvelope> {
    let mut result = Vec::new();
    if let Some(rooms) = payload
        .pointer("/rooms/join")
        .and_then(serde_json::Value::as_object)
    {
        for (room_id, room) in rooms {
            if let Some(events) = room
                .pointer("/timeline/events")
                .and_then(serde_json::Value::as_array)
            {
                for (index, event) in events.iter().enumerate() {
                    let event_id = event
                        .get("event_id")
                        .and_then(serde_json::Value::as_str)
                        .map(str::to_owned)
                        .unwrap_or_else(|| format!("{room_id}:{index}"));
                    result.push(EventEnvelope {
                        source_id: id.to_owned(),
                        event_id: format!("{id}:{event_id}"),
                        payload: serde_json::json!({"room_id": room_id, "event": event, "since": next}),
                        occurred_at: chrono::Utc::now().timestamp(),
                    });
                }
            }
        }
    }
    result
}

/// Resolve only requested Webhooky environment grants using the runtime frame first.
pub fn resolve_webhooky_environment(
    names: &[String],
    environment: &Option<Arc<std::collections::BTreeMap<String, Option<String>>>>,
) -> Vec<(String, zeroize::Zeroizing<String>)> {
    names
        .iter()
        .filter_map(|name| {
            get_env(name, environment).map(|value| (name.clone(), zeroize::Zeroizing::new(value)))
        })
        .collect()
}

fn get_env(
    name: &str,
    environment: &Option<Arc<std::collections::BTreeMap<String, Option<String>>>>,
) -> Option<String> {
    match environment.as_ref().and_then(|values| values.get(name)) {
        Some(value) => value.clone(),
        None => None,
    }
}

enum ChatClient {
    Telegram(noko_chat::telegram::Telegram),
    Discord(noko_chat::discord::Discord),
    Slack(noko_chat::slack::Slack),
}
impl noko_chat::ChatPoller for ChatClient {
    fn poll<'a>(
        &'a self,
        cursor: Option<&'a str>,
        limit: usize,
    ) -> noko_chat::inbound::PollFuture<'a> {
        match self {
            Self::Telegram(client) => client.poll(cursor, limit),
            Self::Discord(client) => client.poll(cursor, limit),
            Self::Slack(client) => client.poll(cursor, limit),
        }
    }
}

async fn run_chat(
    spec: EventSourceSpec,
    deps: SourceDeps,
    rules: Vec<EventRule>,
    dispatcher: Arc<dyn EventDispatcher>,
    cancel: CancellationToken,
    environment: Option<Arc<std::collections::BTreeMap<String, Option<String>>>>,
) -> Result<(), EventError> {
    let invalid = || EventError::Invalid("chat source configuration unavailable".into());
    let (id, path, client, filters) = match spec {
        EventSourceSpec::Telegram {
            id,
            base_url,
            token_env,
            cursor_path,
            ..
        } => {
            let token = noko_chat::SecretString::new(
                get_env(&token_env, &environment).ok_or_else(invalid)?,
            );
            (
                id,
                cursor_path,
                ChatClient::Telegram(
                    noko_chat::telegram::Telegram::new(&base_url, token).map_err(|_| invalid())?,
                ),
                None,
            )
        }
        EventSourceSpec::Slack {
            id,
            base_url,
            token_env,
            channel,
            cursor_path,
            ..
        } => {
            let token = noko_chat::SecretString::new(
                get_env(&token_env, &environment).ok_or_else(invalid)?,
            );
            (
                id,
                cursor_path,
                ChatClient::Slack(
                    noko_chat::slack::Slack::new(&base_url, token, channel)
                        .map_err(|_| invalid())?,
                ),
                None,
            )
        }
        EventSourceSpec::Discord {
            id,
            base_url,
            token_env,
            channel,
            cursor_path,
            ignore_bots,
            ignore_self,
            require_mention,
            bot_application_id,
            ..
        } => {
            let filters = noko_chat::DiscordFilters::new(
                ignore_bots,
                ignore_self,
                require_mention,
                bot_application_id,
            )
            .map_err(|_| invalid())?;
            let token = noko_chat::SecretString::new(
                get_env(&token_env, &environment).ok_or_else(invalid)?,
            );
            (
                id,
                cursor_path,
                ChatClient::Discord(
                    noko_chat::discord::Discord::new(&base_url, token, channel, filters.clone())
                        .map_err(|_| invalid())?,
                ),
                Some(filters),
            )
        }
        _ => return Err(invalid()),
    };
    let mut source = crate::sources::chat::ChatSource::new(id, client, filters).with_persistence(
        &deps.event_root,
        &path,
        deps.receipts,
    )?;
    let mut interval = tokio::time::interval(Duration::from_secs(1));
    loop {
        tokio::select! {
            () = cancel.cancelled() => return Ok(()),
            _ = interval.tick() => {
                tokio::select! {
                    () = cancel.cancelled() => return Ok(()),
                    result = source.poll_once(&rules, dispatcher.as_ref(), deps.read_only) => {
                        if result.is_err() { eprintln!("chat source poll failed"); }
                    }
                }
            }
        }
    }
}

fn envelope(id: &str, payload: serde_json::Value) -> EventEnvelope {
    EventEnvelope {
        source_id: id.to_owned(),
        event_id: uuid::Uuid::now_v7().to_string(),
        payload,
        occurred_at: chrono::Utc::now().timestamp(),
    }
}
fn record_outcome(
    result: Result<DispatchOutcome, EventError>,
    envelope: &EventEnvelope,
    rule: &EventRule,
    deps: &SourceDeps,
    dispatcher: &dyn EventDispatcher,
) {
    let outcome = result.unwrap_or_else(|e| DispatchOutcome::Failed {
        reason: e.to_string(),
    });
    if let DispatchOutcome::Failed { reason } = &outcome {
        eprintln!("event dispatch failed: {reason}");
    }
    if let Some(log) = &deps.receipts {
        let receipt = EventReceipt {
            receipt_id: dispatcher.receipt_id(envelope, rule),
            event_id: envelope.event_id.clone(),
            envelope: envelope.clone(),
            rule_id: rule.id.clone(),
            outcome,
        };
        if let Err(e) = log.append(&receipt) {
            eprintln!("event receipt failed: {e}");
        }
    }
}

async fn run_cron(
    id: String,
    expression: &str,
    policy: crate::OverlapPolicy,
    rules: Vec<EventRule>,
    dispatcher: Arc<dyn EventDispatcher>,
    cancel: CancellationToken,
    deps: SourceDeps,
) -> Result<(), EventError> {
    run_cron_with_clock(
        id,
        expression,
        policy,
        rules,
        dispatcher,
        cancel,
        (deps, Arc::new(|| chrono::Utc::now().timestamp())),
    )
    .await
}

type Clock = Arc<dyn Fn() -> i64 + Send + Sync>;
async fn run_cron_with_clock(
    id: String,
    expression: &str,
    policy: crate::OverlapPolicy,
    rules: Vec<EventRule>,
    dispatcher: Arc<dyn EventDispatcher>,
    cancel: CancellationToken,
    (deps, clock): (SourceDeps, Clock),
) -> Result<(), EventError> {
    let schedule =
        noko_cron::Schedule::parse(expression).map_err(|e| EventError::Invalid(e.to_string()))?;
    let mut interval = tokio::time::interval(Duration::from_millis(250));
    interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut running = tokio::task::JoinSet::new();
    let mut overlap = CronOverlap::default();
    let mut queued = 0usize;
    let mut last_checked = clock() - 1;
    loop {
        tokio::select! {
            () = cancel.cancelled() => { running.abort_all(); while running.join_next().await.is_some() {} return Ok(()); },
            Some(result) = running.join_next(), if !running.is_empty() => {
                overlap.settle();
                if let Err(e) = result { eprintln!("event dispatch task failed: {e}"); }
                if queued > 0 && running.is_empty() { queued -= 1; overlap.admit(policy); spawn_cron(&mut running, &id, &rules, &dispatcher, &deps); }
            },
            _ = interval.tick() => {
                let now = clock();
                // Collapse all missed occurrences into a single fire per tick.
                let first = (last_checked + 1).max(now.saturating_sub(noko_cron::MAXIMUM_CATCH_UP_SECONDS as i64));
                let due = cron_due(&schedule, first, now);
                if due {
                    if !running.is_empty() {
                        match policy {
                            crate::OverlapPolicy::Skip => { overlap.admit(policy); last_checked = last_checked.max(now); continue; },
                            crate::OverlapPolicy::Queue => { queued = 1; last_checked = last_checked.max(now); continue; },
                            crate::OverlapPolicy::CancelRunning => { running.abort_all(); while running.join_next().await.is_some() { overlap.settle(); } },
                            crate::OverlapPolicy::Concurrent => {},
                        }
                    }
                    if overlap.admit(policy) { spawn_cron(&mut running, &id, &rules, &dispatcher, &deps); }
                }
                last_checked = last_checked.max(now);
            }
        }
    }
}
fn spawn_cron(
    running: &mut tokio::task::JoinSet<()>,
    id: &str,
    rules: &[EventRule],
    dispatcher: &Arc<dyn EventDispatcher>,
    deps: &SourceDeps,
) {
    let id = id.to_owned();
    let rules = rules.to_vec();
    let dispatcher = dispatcher.clone();
    let deps = deps.clone();
    running.spawn(async move {
        let envelope = envelope(&id, serde_json::json!({}));
        if let Err(error) = validate_envelope(&envelope) {
            eprintln!("invalid cron event: {}", error.message);
            return;
        }
        for rule in &rules {
            if deps.read_only {
                dispatcher.suppressed();
            } else {
                record_outcome(
                    dispatcher.dispatch(&envelope, rule).await,
                    &envelope,
                    rule,
                    &deps,
                    dispatcher.as_ref(),
                );
            }
        }
    });
}

fn cron_due(schedule: &noko_cron::Schedule, first: i64, now: i64) -> bool {
    (first..=now).any(|second| {
        chrono::DateTime::from_timestamp(second, 0)
            .is_some_and(|instant| schedule.matches(instant.with_timezone(&chrono_tz::UTC)))
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn webhooky_environment_is_limited_to_granted_names() {
        let frame = Arc::new(std::collections::BTreeMap::from([
            ("PATH".into(), Some("synthetic".into())),
            ("OMITTED".into(), None),
            ("UNGRANTED".into(), Some("hidden".into())),
        ]));
        let names = vec!["PATH".into(), "OMITTED".into()];
        let resolved = resolve_webhooky_environment(&names, &Some(frame));
        assert_eq!(resolved.len(), 1);
        assert_eq!(resolved[0].0, "PATH");
        assert_eq!(resolved[0].1.as_str(), "synthetic");
        assert!(resolve_webhooky_environment(&["PATH".into()], &None).is_empty());
    }
    #[tokio::test]
    async fn cron_catchup_collapses_missed_fires() {
        use std::sync::atomic::{AtomicI64, AtomicUsize, Ordering};
        struct Blocking(Arc<AtomicUsize>);
        impl EventDispatcher for Blocking {
            fn dispatch<'a>(
                &'a self,
                _: &'a EventEnvelope,
                _: &'a EventRule,
            ) -> crate::contract::DispatchFuture<'a> {
                Box::pin(async move {
                    self.0.fetch_add(1, Ordering::SeqCst);
                    std::future::pending().await
                })
            }
        }
        let root = tempfile::tempdir().unwrap();
        let count = Arc::new(AtomicUsize::new(0));
        let now = Arc::new(AtomicI64::new(1_700_000_000));
        let clock_now = now.clone();
        let cancel = CancellationToken::new();
        let run = run_cron_with_clock(
            "cron".into(),
            "* * * * * *",
            crate::OverlapPolicy::Concurrent,
            vec![EventRule {
                id: "r".into(),
                source: "cron".into(),
                workflow: "w".into(),
                input_template: serde_json::json!({}),
            }],
            Arc::new(Blocking(count.clone())),
            cancel.clone(),
            (
                SourceDeps {
                    event_plugins: None,
                    event_root: root.path().canonicalize().unwrap(),
                    receipts: None,
                    read_only: false,
                },
                Arc::new(move || clock_now.load(Ordering::SeqCst)),
            ),
        );
        let watch = async {
            tokio::time::timeout(Duration::from_secs(2), async {
                while count.load(Ordering::SeqCst) == 0 {
                    tokio::task::yield_now().await;
                }
            })
            .await
            .unwrap();
            now.fetch_add(3600, Ordering::SeqCst);
            tokio::time::sleep(Duration::from_millis(600)).await;
            cancel.cancel();
        };
        let (result, ()) = tokio::join!(run, watch);
        result.unwrap();
        assert_eq!(count.load(Ordering::SeqCst), 2);
    }
}
