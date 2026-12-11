//! Durable routines executed with host-supplied authority and event policy.
use std::{
    cell::{Cell, RefCell},
    collections::BTreeMap,
    path::PathBuf,
    sync::Arc,
};

use super::{BuiltinWorkflow, composition::OwnerRoot};
use noko_clock::{Clock, SystemClock};
use noko_registry::routine::{Activator, RoutineService, RoutineStore};
use noko_routine::{RoutineFilter, RoutineRecord, RoutineStatus};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use noko_store_sqlite::{SqliteStore, routine as db};
use noko_workflow::model::WorkflowId;
use serde_json::{Map, Value, json};

const MAX_INPUT: usize = 1_000_000;

/// Trusted host lookup for routine bot identifiers.
pub type BotLookup = dyn Fn(&str) -> bool + Send + Sync;

/// A host-created binding; neither paths nor authority come from workflow input.
pub struct RoutineBuiltinWorkflow<'a> {
    store: Arc<SqliteStore>,
    pub workflow_id: WorkflowId,
    event_root: PathBuf,
    store_root: String,
    pub activator: Option<Arc<dyn Activator + Send + Sync>>,
    pub bot_exists: Option<Arc<BotLookup>>,
    pub fallback: &'a dyn BuiltinWorkflow,
}

impl<'a> RoutineBuiltinWorkflow<'a> {
    /// Open workflow-specific routine storage beneath an authenticated owner root.
    pub fn new(
        owner: &OwnerRoot,
        workflow_id: WorkflowId,
        activator: Option<Arc<dyn Activator + Send + Sync>>,
        bot_exists: Option<Arc<BotLookup>>,
        fallback: &'a dyn BuiltinWorkflow,
    ) -> Result<Self, AdapterError> {
        let root = owner
            .as_path()
            .join("routines")
            .join(noko_memory::digest::sha256_hex(
                workflow_id.as_str().as_bytes(),
            ));
        let database_root = root.clone();
        noko_fsafe::ensure_private_dir(&database_root, &Default::default())
            .map_err(|_| invalid())?;
        let store = Arc::new(SqliteStore::from_database(
            noko_store_sqlite::schema::open(&database_root).map_err(|_| invalid())?,
        ));
        Ok(Self {
            store,
            workflow_id,
            event_root: root,
            store_root: database_root.to_string_lossy().into_owned(),
            activator,
            bot_exists,
            fallback,
        })
    }
}

#[derive(Clone, Copy)]
enum ActivatorRejection {
    WorkflowOutsideGrant,
    NotGranted,
}
impl ActivatorRejection {
    fn from_reason(reason: &str) -> Option<Self> {
        match reason {
            "workflow is outside the grant" => Some(Self::WorkflowOutsideGrant),
            "deactivation is not granted" => Some(Self::NotGranted),
            _ => None,
        }
    }
    fn message(self) -> &'static str {
        match self {
            Self::WorkflowOutsideGrant => "workflow is outside the grant",
            Self::NotGranted => "deactivation is not granted",
        }
    }
}
struct RedactedActivator<'a> {
    inner: &'a dyn Activator,
    rejection: Cell<Option<ActivatorRejection>>,
}
impl RedactedActivator<'_> {
    fn preflight(&self, result: Result<(), String>) -> Result<(), String> {
        result.map_err(|reason| {
            self.rejection.set(ActivatorRejection::from_reason(&reason));
            "invalid or unauthorized routine request".into()
        })
    }
    fn rejection(&self) -> AdapterError {
        self.rejection
            .get()
            .map_or_else(invalid, |reason| AdapterError(reason.message().into()))
    }
}
impl Activator for RedactedActivator<'_> {
    fn validate_deactivation_target(&self, workflow: &str) -> Result<(), String> {
        self.preflight(self.inner.validate_deactivation_target(workflow))
    }
    fn authorize_deactivation(&self, workflow: &str) -> Result<(), String> {
        self.preflight(self.inner.authorize_deactivation(workflow))
    }
    fn deactivate(&self, workflow: &str) -> Result<(), String> {
        self.inner
            .deactivate(workflow)
            .map_err(|_| "invalid or unauthorized routine request".into())
    }
}

fn routine_service_rejection(
    _error: noko_registry::routine::RoutineServiceError,
    activator: Option<&RedactedActivator<'_>>,
) -> AdapterError {
    activator.map_or_else(invalid, RedactedActivator::rejection)
}

struct Store<'a> {
    db: &'a SqliteStore,
    root: &'a str,
    origin: Option<Value>,
    origins: &'a RefCell<BTreeMap<String, Option<Value>>>,
}
impl RoutineStore for Store<'_> {
    fn routine_store_root(&self) -> &str {
        self.root
    }
    fn load(&self, id: &str) -> Result<Option<RoutineRecord>, String> {
        let item = self
            .db
            .transaction(|tx| db::get_with_origin_bounded(tx, id, MAX_INPUT * 2))
            .map_err(|e| e.to_string())?;
        Ok(item.map(|(record, origin)| {
            self.origins.borrow_mut().insert(record.id.clone(), origin);
            record
        }))
    }
    fn list(&self, filter: &RoutineFilter) -> Result<Vec<RoutineRecord>, String> {
        let items = self
            .db
            .transaction(|tx| db::list_with_origin_bounded(tx, filter, MAX_INPUT * 4))
            .map_err(|e| e.to_string())?;
        Ok(items
            .into_iter()
            .map(|(record, origin)| {
                self.origins.borrow_mut().insert(record.id.clone(), origin);
                record
            })
            .collect())
    }
    fn compare_write(
        &mut self,
        id: &str,
        expected: Option<&RoutineRecord>,
        replacement: Option<&RoutineRecord>,
    ) -> Result<(), String> {
        if let Some(record) = replacement {
            let origin = if expected.is_none() {
                self.origin.clone()
            } else {
                self.origins.borrow().get(id).cloned().flatten()
            };
            bounded_record(record, origin.as_ref()).map_err(|e| e.to_string())?;
        }
        let changed = self
            .db
            .immediate_transaction(|tx| {
                if db::get_with_origin_bounded(tx, id, MAX_INPUT * 2)?
                    .as_ref()
                    .map(|(record, _)| record)
                    != expected
                {
                    return Ok(false);
                }
                match replacement {
                    Some(record) if expected.is_none() => {
                        db::create_with_origin(tx, record, self.origin.as_ref())?
                    }
                    Some(record) => {
                        if !db::update(tx, record)? {
                            return Ok(false);
                        }
                    }
                    None => {
                        if !db::delete(tx, id)? {
                            return Ok(false);
                        }
                    }
                }
                Ok(true)
            })
            .map_err(|e| e.to_string())?;
        if changed {
            Ok(())
        } else {
            Err("routine conflict".into())
        }
    }
}
fn bounded_record(record: &RoutineRecord, origin: Option<&Value>) -> Result<(), AdapterError> {
    let mut value = serde_json::to_value(record).map_err(|_| invalid())?;
    if let Some(origin) = origin {
        value
            .as_object_mut()
            .ok_or_else(invalid)?
            .insert("origin".into(), origin.clone());
    }
    if serde_json::to_vec(&value).map_err(|_| invalid())?.len() > MAX_INPUT * 2 {
        return Err(invalid());
    }
    Ok(())
}
fn invalid() -> AdapterError {
    AdapterError("invalid or unauthorized routine request".into())
}
pub(super) fn is_routine(id: &str) -> bool {
    matches!(
        id,
        "noko/routine-create"
            | "noko/routine-complete"
            | "noko/routine-get"
            | "noko/routine-list"
            | "noko/routine-update-status"
            | "noko/routine-delete"
    )
}
fn status(value: &str) -> Result<RoutineStatus, AdapterError> {
    match value {
        "active" => Ok(RoutineStatus::Active),
        "disabled" => Ok(RoutineStatus::Disabled),
        "completed" => Ok(RoutineStatus::Completed),
        _ => Err(invalid()),
    }
}
fn text<'a>(
    config: &'a Map<String, Value>,
    input: &'a Map<String, Value>,
    key: &str,
) -> Option<&'a str> {
    let parse = |value: &'a Value| value.as_str().map(str::trim).filter(|s| !s.is_empty());
    config
        .get(key)
        .and_then(parse)
        .or_else(|| input.get(key).and_then(parse))
}
fn boolean(config: &Map<String, Value>, input: &Map<String, Value>, key: &str) -> Option<bool> {
    config
        .get(key)
        .and_then(Value::as_bool)
        .or_else(|| input.get(key).and_then(Value::as_bool))
}
fn required<'a>(
    config: &'a Map<String, Value>,
    input: &'a Map<String, Value>,
    key: &str,
) -> Result<&'a str, AdapterError> {
    text(config, input, key).ok_or_else(invalid)
}
fn render(template: &str, input: &Value) -> Result<String, AdapterError> {
    let mut rest = template;
    let mut output = String::new();
    while let Some(start) = rest.find("{{") {
        output.push_str(&rest[..start]);
        rest = &rest[start + 2..];
        let Some(end) = rest.find("}}") else {
            output.push_str("{{");
            break;
        };
        let raw = &rest[..end];
        let path = raw.trim();
        if path.is_empty()
            || !path
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"_.-".contains(&c))
        {
            output.push_str("{{");
            output.push_str(raw);
            output.push_str("}}");
        } else {
            let value = path
                .split('.')
                .filter(|s| !s.is_empty())
                .try_fold(input, |value, part| value.get(part));
            if let Some(value) = value {
                match value {
                    Value::Null => {}
                    Value::String(s) => output.push_str(s),
                    _ => {
                        let mut value = value.clone();
                        value.sort_all_objects();
                        output.push_str(&value.to_string());
                    }
                }
            }
        }
        if output.len() > MAX_INPUT {
            return Err(invalid());
        }
        rest = &rest[end + 2..];
    }
    output.push_str(rest);
    if output.len() > MAX_INPUT {
        return Err(invalid());
    }
    Ok(output)
}
struct RenderBudget(usize);
impl std::io::Write for RenderBudget {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.0 = self
            .0
            .checked_sub(bytes.len())
            .ok_or_else(|| std::io::Error::other("routine template limit"))?;
        Ok(bytes.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}
fn render_value(
    value: &Value,
    variables: &Value,
    budget: &mut RenderBudget,
    depth: usize,
) -> Result<Value, AdapterError> {
    if depth > 64 {
        return Err(invalid());
    }
    match value {
        Value::String(template) => {
            let trimmed = template.trim();
            let path = trimmed
                .strip_prefix("{{")
                .and_then(|v| v.strip_suffix("}}"))
                .map(str::trim);
            if let Some(path) = path.filter(|p| {
                !p.is_empty()
                    && p.bytes()
                        .all(|c| c.is_ascii_alphanumeric() || b"_.-".contains(&c))
            }) && let Some(found) = path
                .split('.')
                .filter(|s| !s.is_empty())
                .try_fold(variables, |v, part| v.get(part))
            {
                serde_json::to_writer(&mut *budget, found).map_err(|_| invalid())?;
                return Ok(found.clone());
            }
            let result = Value::String(render(template, variables)?);
            serde_json::to_writer(&mut *budget, &result).map_err(|_| invalid())?;
            Ok(result)
        }
        Value::Array(items) => items
            .iter()
            .map(|item| render_value(item, variables, budget, depth + 1))
            .collect::<Result<Vec<_>, _>>()
            .map(Value::Array),
        Value::Object(items) => items
            .iter()
            .map(|(key, item)| {
                serde_json::to_writer(&mut *budget, key).map_err(|_| invalid())?;
                Ok((
                    key.clone(),
                    render_value(item, variables, budget, depth + 1)?,
                ))
            })
            .collect::<Result<Map<_, _>, AdapterError>>()
            .map(Value::Object),
        _ => {
            serde_json::to_writer(&mut *budget, value).map_err(|_| invalid())?;
            Ok(value.clone())
        }
    }
}
fn view(record: &RoutineRecord, origin: Option<Value>) -> Value {
    let overlap = record.overlap.as_ref();
    json!({"routineId":record.id,"name":record.name,"instruction":record.instruction,"task":record.task,"schedule":record.schedule,"timezone":record.timezone,"workflowName":record.workflow,"completionCriteria":record.completion_criteria,"status":record.status,"createdAt":record.created_at,"updatedAt":record.updated_at,"completedAt":record.completed_at,"completionNote":record.completion_note,"lastRunAt":record.last_run_at,"runCount":record.run_count,"sourceId":format!("{}-cron",record.id),"bindingId":format!("{}-binding",record.id),"deactivateWorkflowOnCompletion":record.deactivate_workflow_on_completion,"origin":origin,"overlapPolicy":overlap.and_then(|v| v.policy.as_ref()),"maxQueuedRuns":overlap.and_then(|v| v.max_queued_runs),"maxConcurrentRuns":overlap.and_then(|v| v.max_concurrent_runs),"botId":record.bot_id})
}
impl BuiltinWorkflow for RoutineBuiltinWorkflow<'_> {
    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if is_routine(id) {
            Box::pin(async { Err(invalid()) })
        } else {
            self.fallback.execute(id, request)
        }
    }
    fn execute_authored<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if is_routine(id) {
            Box::pin(async { Err(invalid()) })
        } else {
            self.fallback.execute_authored(id, request, authored)
        }
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if !is_routine(id) {
            return self
                .fallback
                .execute_for_workflow(id, request, authored, workflow_id);
        }
        Box::pin(async move {
            if workflow_id != &self.workflow_id
                || request.cancel.is_cancelled()
                || authored.version.is_some_and(|v| v != "1")
            {
                return Err(invalid());
            }
            let empty = Map::new();
            let raw_config = authored.config.unwrap_or(&empty);
            let input = request.input.as_object().ok_or_else(invalid)?;
            if serde_json::to_vec(raw_config).map_err(|_| invalid())?.len() > MAX_INPUT
                || serde_json::to_vec(input).map_err(|_| invalid())?.len() > MAX_INPUT
            {
                return Err(invalid());
            }
            let mut variables = input.clone();
            variables.insert("input".into(), request.input.clone());
            let variables = Value::Object(variables);
            let mut budget = RenderBudget(MAX_INPUT);
            let rendered = raw_config
                .iter()
                .map(|(key, value)| {
                    serde_json::to_writer(&mut budget, key).map_err(|_| invalid())?;
                    Ok((
                        key.clone(),
                        render_value(value, &variables, &mut budget, 0)?,
                    ))
                })
                .collect::<Result<Map<_, _>, AdapterError>>()?;
            let config = &rendered;
            let op = id.strip_prefix("noko/routine-").ok_or_else(invalid)?;
            let mut result =
                json!({"status":"ok","addon":id,"operation":op,"stepId":request.operation_id});
            if op == "complete" && boolean(config, input, "conditionMet") == Some(false) {
                result["completed"] = json!(false);
                result["routineId"] = json!(text(config, input, "routineId").unwrap_or("-"));
                result["reason"] = json!("completion condition not met; routine stays active");
                return Ok(NodeOutcome { output: result });
            }
            if [config, input].iter().any(|m| {
                [
                    "eventRoot",
                    "routineStoreRoot",
                    "routineStore",
                    "owner",
                    "storeId",
                ]
                .iter()
                .any(|k| m.contains_key(*k))
            }) {
                return Err(invalid());
            }
            let origin = config
                .get("origin")
                .filter(|v| v.is_object())
                .or_else(|| input.get("origin").filter(|v| v.is_object()))
                .cloned();
            let origins = RefCell::new(BTreeMap::new());
            let mut store = Store {
                db: &self.store,
                root: &self.store_root,
                origin: origin.clone(),
                origins: &origins,
            };
            let clock = SystemClock;
            let activator = self.activator.as_deref().map(|inner| RedactedActivator {
                inner,
                rejection: Cell::new(None),
            });
            let mut service = RoutineService::new(
                &mut store,
                &self.event_root,
                &clock,
                activator.as_ref().map(|v| v as &dyn Activator),
                self.bot_exists
                    .as_deref()
                    .map(|v| v as &dyn Fn(&str) -> bool),
            );
            let outcome = match op {
                "create" => {
                    let name = text(config, input, "name")
                        .or_else(|| text(config, input, "routineName"))
                        .ok_or_else(invalid)?;
                    let workflow = text(config, input, "workflowName")
                        .or_else(|| text(config, input, "workflow"))
                        .ok_or_else(invalid)?;
                    let schedule = match (
                        text(config, input, "schedule"),
                        text(config, input, "every"),
                    ) {
                        (Some(s), None) => s.to_owned(),
                        (None, Some(e)) => noko_cron::expression_every(e).map_err(|_| invalid())?,
                        _ => return Err(invalid()),
                    };
                    let now = clock.now();
                    let record = RoutineRecord {
                        id: format!("routine-{}", uuid::Uuid::new_v4()),
                        name: name.into(),
                        task: required(config, input, "task")?.into(),
                        schedule,
                        workflow: workflow.into(),
                        bot_id: None,
                        remote: None,
                        completion_criteria: text(config, input, "completionCriteria")
                            .map(str::to_owned),
                        timezone: text(config, input, "timezone").map(str::to_owned),
                        deactivate_workflow_on_completion: boolean(
                            config,
                            input,
                            "deactivateWorkflowOnCompletion",
                        )
                        .unwrap_or(false),
                        overlap: None,
                        instruction: text(config, input, "instruction").map(str::to_owned),
                        status: RoutineStatus::Active,
                        completed_at: None,
                        completion_note: None,
                        last_run_at: None,
                        run_count: 0,
                        created_at: now,
                        updated_at: now,
                    };
                    bounded_record(&record, origin.as_ref())?;
                    let m = service
                        .create(record)
                        .map_err(|error| routine_service_rejection(error, activator.as_ref()))?;
                    Some((m.routine, m.diagnostics, "created"))
                }
                "complete" => {
                    let id = required(config, input, "routineId")?;
                    let mut candidate = service.get(id).map_err(|_| invalid())?;
                    candidate.status = RoutineStatus::Completed;
                    candidate.updated_at = clock.now();
                    candidate.completed_at = Some(candidate.updated_at);
                    candidate.completion_note = text(config, input, "note").map(str::to_owned);
                    bounded_record(
                        &candidate,
                        origins.borrow().get(id).and_then(Option::as_ref),
                    )?;
                    let m = service
                        .complete_with_note(
                            required(config, input, "routineId")?,
                            text(config, input, "note").map(str::to_owned),
                        )
                        .map_err(|error| routine_service_rejection(error, activator.as_ref()))?;
                    Some((m.routine, m.diagnostics, "completed"))
                }
                "get" => {
                    let record = service
                        .get(required(config, input, "routineId")?)
                        .map_err(|_| invalid())?;
                    Some((record, Vec::new(), "get"))
                }
                "update-status" => {
                    let id = required(config, input, "routineId")?;
                    let new_status = status(required(config, input, "status")?)?;
                    let mut candidate = service.get(id).map_err(|_| invalid())?;
                    candidate.status = new_status;
                    candidate.updated_at = clock.now();
                    if new_status == RoutineStatus::Active {
                        candidate.completed_at = None;
                        candidate.completion_note = None;
                    }
                    bounded_record(
                        &candidate,
                        origins.borrow().get(id).and_then(Option::as_ref),
                    )?;
                    let m = service
                        .set_status(
                            required(config, input, "routineId")?,
                            status(required(config, input, "status")?)?,
                        )
                        .map_err(|_| invalid())?;
                    Some((m.routine, m.diagnostics, "update-status"))
                }
                "delete" => {
                    let m = service
                        .delete(required(config, input, "routineId")?)
                        .map_err(|_| invalid())?;
                    result["deleted"] = json!(true);
                    result["routineId"] = json!(m.routine.id);
                    result["diagnostics"] = json!(m.diagnostics);
                    None
                }
                "list" => {
                    let configured = config
                        .get("limit")
                        .and_then(Value::as_i64)
                        .or_else(|| input.get("limit").and_then(Value::as_i64));
                    let limit =
                        configured.map_or(Ok(100), |v| u32::try_from(v).map_err(|_| invalid()))?;
                    let filter = RoutineFilter {
                        status: text(config, input, "status").map(status).transpose()?,
                        workflow: text(config, input, "workflowName").map(str::to_owned),
                        limit: Some(limit),
                    };
                    let records = service.list_filtered(&filter).map_err(|_| invalid())?;
                    let mut views = Vec::with_capacity(records.len());
                    for record in &records {
                        let origin = origins.borrow().get(&record.id).cloned().flatten();
                        views.push(view(record, origin));
                    }
                    result["count"] = json!(views.len());
                    result["routines"] = json!(views);
                    None
                }
                _ => return Err(invalid()),
            };
            if let Some((record, diagnostics, kind)) = outcome {
                let origin = if kind == "created" {
                    origin
                } else {
                    origins.borrow().get(&record.id).cloned().flatten()
                };
                result["routineId"] = json!(record.id);
                result["routine"] = view(&record, origin);
                if kind == "created" || kind == "completed" {
                    result[kind] = json!(true);
                }
                if kind == "update-status" {
                    result["status"] = json!(record.status);
                }
                if kind != "get" {
                    result["diagnostics"] = json!(diagnostics);
                }
            }
            if matches!(op, "get" | "list")
                && serde_json::to_vec(&result).map_err(|_| invalid())?.len() > MAX_INPUT * 4
            {
                return Err(invalid());
            }
            Ok(NodeOutcome { output: result })
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rendered_json_has_sorted_keys() {
        assert_eq!(
            render("{{ v }}", &json!({"v": {"z": 1, "a": {"y": 2, "b": 3}}})).unwrap(),
            r#"{"a":{"b":3,"y":2},"z":1}"#
        );
    }
    #[test]
    fn store_error_path_is_redacted() {
        struct FailingStore;
        impl RoutineStore for FailingStore {
            fn routine_store_root(&self) -> &str {
                "unused"
            }
            fn load(&self, _: &str) -> Result<Option<RoutineRecord>, String> {
                Err("store failed: /private/synthetic/routine.sqlite".into())
            }
            fn list(&self, _: &RoutineFilter) -> Result<Vec<RoutineRecord>, String> {
                unreachable!()
            }
            fn compare_write(
                &mut self,
                _: &str,
                _: Option<&RoutineRecord>,
                _: Option<&RoutineRecord>,
            ) -> Result<(), String> {
                unreachable!()
            }
        }
        let mut store = FailingStore;
        let clock = SystemClock;
        let service =
            RoutineService::new(&mut store, std::path::Path::new("."), &clock, None, None);
        let error = service.get("routine").unwrap_err();
        assert!(error.0.contains("/private/synthetic/routine.sqlite"));
        let exposed = routine_service_rejection(error, None).0;
        assert_eq!(exposed, "invalid or unauthorized routine request");
        assert!(!exposed.contains("/private/synthetic/routine.sqlite"));
    }

    #[tokio::test]
    async fn execute_with_activator_redacts_store_failure() {
        struct Allowed(Arc<std::sync::atomic::AtomicBool>);
        impl Activator for Allowed {
            fn validate_deactivation_target(&self, _: &str) -> Result<(), String> {
                self.0.store(true, std::sync::atomic::Ordering::SeqCst);
                Ok(())
            }
            fn deactivate(&self, _: &str) -> Result<(), String> {
                Ok(())
            }
        }
        struct Fallback;
        impl BuiltinWorkflow for Fallback {
            fn execute<'a>(
                &'a self,
                _: &'a str,
                _: &'a PluginExecutionRequest,
            ) -> AdapterFuture<'a, NodeOutcome> {
                Box::pin(async { Err(invalid()) })
            }
        }
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let owner = OwnerRoot::new(
            &root,
            &crate::workflow_plugin::AuthenticatedOwner::for_test("test-owner"),
        )
        .unwrap();
        let workflow = WorkflowId::new("flow").unwrap();
        let reached = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let handler = RoutineBuiltinWorkflow::new(
            &owner,
            workflow.clone(),
            Some(Arc::new(Allowed(reached.clone()))),
            None,
            &Fallback,
        )
        .unwrap();
        let request = PluginExecutionRequest {
            operation_id: "step".into(),
            input: json!({"name":"n", "task":"t", "workflow":"flow", "every":"5m", "deactivateWorkflowOnCompletion":true}),
            attachments: vec![],
            cancel: tokio_util::sync::CancellationToken::new(),
        };
        handler
            .execute_for_workflow(
                "noko/routine-create",
                &request,
                PluginAuthoredContext::default(),
                &workflow,
            )
            .await
            .unwrap();
        let path = root.to_str().unwrap();
        let escaped = path.replace(char::from(39), "''");
        handler.store.transaction(|tx| {
            tx.connection().execute_batch(&format!(
                "CREATE TRIGGER fail_routine_insert BEFORE INSERT ON routines BEGIN SELECT RAISE(ABORT, '{escaped}'); END;"
            )).unwrap();
            Ok(())
        }).unwrap();
        let raw = handler
            .store
            .transaction(|tx| {
                Ok(tx
                    .connection()
                    .execute_batch("INSERT INTO routines SELECT * FROM routines LIMIT 1"))
            })
            .unwrap()
            .unwrap_err()
            .to_string();
        assert!(
            raw.contains(path),
            "raw store error did not contain path: {raw}"
        );
        let count_before: i64 = handler
            .store
            .transaction(|tx| {
                Ok(tx
                    .connection()
                    .query_row("SELECT COUNT(*) FROM routines", [], |row| row.get(0))
                    .unwrap())
            })
            .unwrap();
        let mut request = request;
        request.input["name"] = json!("second");
        reached.store(false, std::sync::atomic::Ordering::SeqCst);
        let error = handler
            .execute_for_workflow(
                "noko/routine-create",
                &request,
                PluginAuthoredContext::default(),
                &workflow,
            )
            .await
            .unwrap_err();
        assert!(reached.load(std::sync::atomic::Ordering::SeqCst));
        let count_after: i64 = handler
            .store
            .transaction(|tx| {
                Ok(tx
                    .connection()
                    .query_row("SELECT COUNT(*) FROM routines", [], |row| row.get(0))
                    .unwrap())
            })
            .unwrap();
        assert_eq!(count_before, 1);
        assert_eq!(count_after, count_before);
        assert_eq!(error.0, "invalid or unauthorized routine request");
        assert!(!error.0.contains(root.to_str().unwrap()));
        handler
            .store
            .transaction(|tx| {
                tx.connection()
                    .execute_batch("DROP TRIGGER fail_routine_insert")
                    .unwrap();
                Ok(())
            })
            .unwrap();
        handler
            .execute_for_workflow(
                "noko/routine-create",
                &request,
                PluginAuthoredContext::default(),
                &workflow,
            )
            .await
            .unwrap();
        let count: i64 = handler
            .store
            .transaction(|tx| {
                Ok(tx
                    .connection()
                    .query_row("SELECT COUNT(*) FROM routines", [], |row| row.get(0))
                    .unwrap())
            })
            .unwrap();
        assert_eq!(count, 2);
    }

    #[test]
    fn record_limit_includes_origin_metadata() {
        let now = SystemClock.now();
        let record = RoutineRecord {
            id: "synthetic".into(),
            name: "name".into(),
            task: "x".repeat(1_970_000),
            schedule: "0 * * * *".into(),
            workflow: "flow".into(),
            bot_id: None,
            remote: None,
            completion_criteria: None,
            timezone: None,
            deactivate_workflow_on_completion: false,
            overlap: None,
            instruction: None,
            status: RoutineStatus::Active,
            completed_at: None,
            completion_note: None,
            last_run_at: None,
            run_count: 0,
            created_at: now,
            updated_at: now,
        };
        let origin = json!({"source":"x".repeat(60_000)});
        assert!(bounded_record(&record, None).is_ok());
        assert!(bounded_record(&record, Some(&origin)).is_err());
    }
}
