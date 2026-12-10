use noko_specialist::store::SqliteSpecialistStore;
use std::collections::BTreeMap;

pub(super) fn validate(opts: &BTreeMap<String, String>) -> Result<(), String> {
    let delivery = ["event-id", "expected-generation", "remote-receipt-id"];
    let dispatch = [
        "task-id",
        "request-id",
        "expected-version",
        "outcome",
        "evidence",
    ];
    if delivery.iter().any(|key| opts.contains_key(*key))
        && delivery.iter().any(|key| !opts.contains_key(*key))
    {
        return Err("delivery reconciliation requires --event-id, --expected-generation, and --remote-receipt-id".into());
    }
    if dispatch.iter().any(|key| opts.contains_key(*key))
        && dispatch.iter().any(|key| !opts.contains_key(*key))
    {
        return Err("dispatch reconciliation requires --task-id, --request-id, --expected-version, --outcome, and --evidence".into());
    }
    if delivery.iter().any(|key| opts.contains_key(*key))
        && dispatch.iter().any(|key| opts.contains_key(*key))
    {
        return Err("delivery and dispatch reconciliation cannot be combined".into());
    }
    Ok(())
}

pub(super) fn run(
    store: &SqliteSpecialistStore<'_>,
    opts: &BTreeMap<String, String>,
) -> Result<serde_json::Value, String> {
    validate(opts)?;
    if let Some(event) = opts.get("event-id") {
        let generation = opts["expected-generation"]
            .parse::<i64>()
            .map_err(|_| "invalid --expected-generation")?;
        store
            .reconcile_delivery(event, generation, &opts["remote-receipt-id"])
            .map_err(|e| e.to_string())?;
        return Ok(serde_json::json!({"eventId": event, "reconciled": true}));
    }
    if let Some(task) = opts.get("task-id") {
        let version = opts["expected-version"]
            .parse::<i64>()
            .map_err(|_| "invalid --expected-version")?;
        store
            .reconcile_dispatch(
                task,
                &opts["request-id"],
                version,
                &opts["outcome"],
                &opts["evidence"],
            )
            .map_err(|e| e.to_string())?;
        return Ok(serde_json::json!({"taskId": task, "reconciled": true}));
    }
    let count = store
        .fence_stale_delivering(chrono::Utc::now())
        .map_err(|e| e.to_string())?;
    let recovery = store
        .immediate(|tx| {
            Ok(tx.connection().query_row(
                "SELECT count(*) FROM specialist_dispatches WHERE state='running'",
                [],
                |row| row.get::<_, i64>(0),
            )?)
        })
        .map_err(|e| e.to_string())?;
    Ok(serde_json::json!({"fenced":count,"runningDispatchesRequireRecovery":recovery}))
}
