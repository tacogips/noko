//! Isolated routine GraphQL domain with host-owned persistence and event authority.
use crate::{Scope, registry::RegistryPrincipal};
use async_graphql::{Context, Enum, ErrorExtensions, InputObject, Object, SimpleObject};
use noko_clock::{Clock, SystemClock};
use noko_registry::routine::{
    Activator, RoutineMutationResult, RoutineService, RoutineServiceError, RoutineStore,
};
use noko_routine::{OverlapSettings, RoutineFilter, RoutineRecord, RoutineStatus};
use noko_store_sqlite::{SqliteStore, routine as db};
use std::{path::PathBuf, sync::Arc};
use tokio::sync::Semaphore;
use tokio_util::task::AbortOnDropHandle;

const ROUTINE_OPERATION_SLOTS: usize = 8;

/// Request authority supplied by the host, never by GraphQL arguments.
#[derive(Clone)]
pub struct RoutinePrincipal {
    pub scope: Scope,
    pub machine: bool,
    pub authenticated: bool,
}

type BotLookup = dyn Fn(&str) -> bool + Send + Sync;

/// Host-owned service configuration. Paths cannot be chosen by requests.
pub struct RoutineProvider {
    store: Arc<SqliteStore>,
    event_root: PathBuf,
    store_root: String,
    activator: Option<Arc<dyn Activator + Send + Sync>>,
    bot_exists: Option<Arc<BotLookup>>,
    operations: Arc<Semaphore>,
}
impl RoutineProvider {
    #[must_use]
    pub fn new(
        store: Arc<SqliteStore>,
        event_root: PathBuf,
        store_root: String,
        activator: Option<Arc<dyn Activator + Send + Sync>>,
        bot_exists: Option<Arc<BotLookup>>,
    ) -> Self {
        Self {
            store,
            event_root,
            store_root,
            activator,
            bot_exists,
            operations: Arc::new(Semaphore::new(ROUTINE_OPERATION_SLOTS)),
        }
    }
    async fn with_service_as<T: Send + 'static>(
        self: &Arc<Self>,
        principal: Option<RegistryPrincipal>,
        enforce_owner: bool,
        operation: impl FnOnce(&mut RoutineService<'_>) -> async_graphql::Result<T> + Send + 'static,
    ) -> async_graphql::Result<T> {
        let provider = Arc::clone(self);
        run_bounded(&self.operations, move || {
            let mut store = Adapter {
                store: &provider.store,
                root: &provider.store_root,
                enforce_owner,
                owner: principal
                    .as_ref()
                    .filter(|p| !p.id.trim().is_empty())
                    .map(|p| p.id.as_str()),
            };
            let request_activator = provider
                .activator
                .as_deref()
                .zip(principal.as_ref())
                .filter(|(_, p)| !p.locally_trusted)
                .map(|(inner, p)| RequestActivator {
                    inner,
                    principal: &p.id,
                });
            let activator = request_activator
                .as_ref()
                .map(|a| a as &dyn Activator)
                .or_else(|| provider.activator.as_deref().map(|a| a as &dyn Activator));
            let clock = SystemClock;
            let mut service = RoutineService::new(
                &mut store,
                &provider.event_root,
                &clock,
                activator,
                provider
                    .bot_exists
                    .as_deref()
                    .map(|v| v as &dyn Fn(&str) -> bool),
            );
            operation(&mut service)
        })
        .await
    }
}

async fn run_bounded<T: Send + 'static>(
    slots: &Arc<Semaphore>,
    operation: impl FnOnce() -> async_graphql::Result<T> + Send + 'static,
) -> async_graphql::Result<T> {
    let permit = Arc::clone(slots).try_acquire_owned().map_err(|_| {
        error(
            "ROUTINE_UNAVAILABLE",
            "routine operation capacity exhausted",
        )
    })?;
    let runtime = tokio::runtime::Handle::try_current().map_err(|_| {
        error(
            "ROUTINE_UNAVAILABLE",
            "routine operation runtime unavailable",
        )
    })?;
    let task = runtime.spawn_blocking(move || {
        // Dropping the request aborts a queued task. Started operations hold
        // their slot until they finish committing or rolling back.
        let _permit = permit;
        operation()
    });
    AbortOnDropHandle::new(task)
        .await
        .map_err(|_| error("ROUTINE_IO_FAILURE", "routine operation failed"))?
}

#[cfg(test)]
mod offload_tests;

struct Adapter<'a> {
    store: &'a SqliteStore,
    root: &'a str,
    owner: Option<&'a str>,
    enforce_owner: bool,
}
impl RoutineStore for Adapter<'_> {
    fn routine_store_root(&self) -> &str {
        self.root
    }
    fn load(&self, id: &str) -> Result<Option<RoutineRecord>, String> {
        self.store
            .transaction(|tx| {
                if self.enforce_owner && db::owner(tx, id)?.as_deref() != self.owner {
                    return Ok(None);
                }
                db::get(tx, id)
            })
            .map_err(|e| e.to_string())
    }
    fn list(&self, filter: &RoutineFilter) -> Result<Vec<RoutineRecord>, String> {
        self.store
            .transaction(|tx| {
                db::list_owned(
                    tx,
                    filter,
                    if self.enforce_owner { self.owner } else { None },
                )
            })
            .map_err(|e| e.to_string())
    }
    fn owner(&self, id: &str) -> Result<Option<String>, String> {
        self.store
            .transaction(|tx| db::owner(tx, id))
            .map_err(|e| e.to_string())
    }
    fn compare_write(
        &mut self,
        id: &str,
        expected: Option<&RoutineRecord>,
        replacement: Option<&RoutineRecord>,
    ) -> Result<(), String> {
        let changed = self
            .store
            .immediate_transaction(|tx| {
                if self.enforce_owner
                    && expected.is_some()
                    && db::owner(tx, id)?.as_deref() != self.owner
                {
                    return Ok(false);
                }
                if db::get(tx, id)?.as_ref() != expected {
                    return Ok(false);
                }
                match replacement {
                    Some(record) if expected.is_none() => match self.owner {
                        Some(owner) => db::create_with_owner(tx, record, owner)?,
                        None => db::create(tx, record)?,
                    },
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

struct RequestActivator<'a> {
    inner: &'a (dyn Activator + Send + Sync),
    principal: &'a str,
}
impl Activator for RequestActivator<'_> {
    fn deactivate(&self, _workflow: &str) -> Result<(), String> {
        Err("routine owner required".into())
    }
    fn validate_deactivation_target(&self, workflow: &str) -> Result<(), String> {
        self.inner.validate_deactivation_target(workflow)
    }
    fn authorize_routine(&self, workflow: &str, owner: Option<&str>) -> Result<(), String> {
        self.inner
            .authorize_owned_deactivation(workflow, self.principal, owner)
    }
    fn deactivate_routine(&self, workflow: &str, owner: Option<&str>) -> Result<(), String> {
        self.inner.deactivate_owned(workflow, self.principal, owner)
    }
}

#[derive(Enum, Copy, Clone, Eq, PartialEq)]
pub enum GraphqlRoutineStatus {
    Active,
    Disabled,
    Completed,
}
impl From<GraphqlRoutineStatus> for RoutineStatus {
    fn from(v: GraphqlRoutineStatus) -> Self {
        match v {
            GraphqlRoutineStatus::Active => Self::Active,
            GraphqlRoutineStatus::Disabled => Self::Disabled,
            GraphqlRoutineStatus::Completed => Self::Completed,
        }
    }
}
impl From<RoutineStatus> for GraphqlRoutineStatus {
    fn from(v: RoutineStatus) -> Self {
        match v {
            RoutineStatus::Active => Self::Active,
            RoutineStatus::Disabled => Self::Disabled,
            RoutineStatus::Completed => Self::Completed,
        }
    }
}
#[derive(Enum, Copy, Clone, Eq, PartialEq)]
#[graphql(name = "EventOverlapPolicy")]
pub enum GraphqlOverlapPolicy {
    #[graphql(name = "skip")]
    Skip,
    #[graphql(name = "cancelRunning")]
    CancelRunning,
    #[graphql(name = "queue")]
    Queue,
    #[graphql(name = "concurrent")]
    Concurrent,
}
impl GraphqlOverlapPolicy {
    fn raw(self) -> &'static str {
        match self {
            Self::Skip => "skip",
            Self::CancelRunning => "cancelRunning",
            Self::Queue => "queue",
            Self::Concurrent => "concurrent",
        }
    }
}

#[derive(SimpleObject)]
#[graphql(name = "Routine")]
pub struct Routine {
    routine_id: String,
    name: String,
    instruction: Option<String>,
    task: String,
    schedule: String,
    timezone: Option<String>,
    workflow_name: String,
    completion_criteria: Option<String>,
    status: GraphqlRoutineStatus,
    created_at: String,
    updated_at: String,
    completed_at: Option<String>,
    completion_note: Option<String>,
    last_run_at: Option<String>,
    run_count: i32,
    source_id: String,
    binding_id: String,
    deactivate_workflow_on_completion: bool,
    overlap_policy: Option<GraphqlOverlapPolicy>,
    max_queued_runs: Option<i32>,
    max_concurrent_runs: Option<i32>,
    bot_id: Option<String>,
}
impl TryFrom<RoutineRecord> for Routine {
    type Error = async_graphql::Error;
    fn try_from(r: RoutineRecord) -> Result<Self, Self::Error> {
        let overlap = r.overlap.unwrap_or_default();
        let policy = match overlap.policy.as_deref() {
            None => None,
            Some("skip") => Some(GraphqlOverlapPolicy::Skip),
            Some("cancelRunning") => Some(GraphqlOverlapPolicy::CancelRunning),
            Some("queue") => Some(GraphqlOverlapPolicy::Queue),
            Some("concurrent") => Some(GraphqlOverlapPolicy::Concurrent),
            Some(_) => return Err(error("ROUTINE_IO_FAILURE", "invalid stored overlap")),
        };
        Ok(Self {
            source_id: format!("{}-cron", r.id),
            binding_id: format!("{}-binding", r.id),
            routine_id: r.id,
            name: r.name,
            instruction: r.instruction,
            task: r.task,
            schedule: r.schedule,
            timezone: r.timezone,
            workflow_name: r.workflow,
            completion_criteria: r.completion_criteria,
            status: r.status.into(),
            created_at: r.created_at.to_rfc3339(),
            updated_at: r.updated_at.to_rfc3339(),
            completed_at: r.completed_at.map(|v| v.to_rfc3339()),
            completion_note: r.completion_note,
            last_run_at: r.last_run_at.map(|v| v.to_rfc3339()),
            run_count: i32::try_from(r.run_count)
                .map_err(|_| error("ROUTINE_IO_FAILURE", "run count out of range"))?,
            deactivate_workflow_on_completion: r.deactivate_workflow_on_completion,
            overlap_policy: policy,
            max_queued_runs: overlap
                .max_queued_runs
                .map(i32::try_from)
                .transpose()
                .map_err(|_| error("ROUTINE_IO_FAILURE", "queue limit out of range"))?,
            max_concurrent_runs: overlap
                .max_concurrent_runs
                .map(i32::try_from)
                .transpose()
                .map_err(|_| error("ROUTINE_IO_FAILURE", "concurrency limit out of range"))?,
            bot_id: r.bot_id,
        })
    }
}
#[derive(InputObject)]
#[graphql(name = "RoutineFilter")]
pub struct Filter {
    status: Option<GraphqlRoutineStatus>,
    workflow_name: Option<String>,
    limit: Option<i32>,
    routine_store_root: Option<String>,
}
#[derive(InputObject)]
#[graphql(name = "CreateRoutineInput")]
pub struct CreateInput {
    name: String,
    instruction: Option<String>,
    task: String,
    schedule: Option<String>,
    every: Option<String>,
    timezone: Option<String>,
    workflow_name: String,
    completion_criteria: Option<String>,
    event_root: Option<String>,
    routine_store_root: Option<String>,
    deactivate_workflow_on_completion: Option<bool>,
    overlap_policy: Option<GraphqlOverlapPolicy>,
    max_queued_runs: Option<i32>,
    max_concurrent_runs: Option<i32>,
    bot_id: Option<String>,
}
#[derive(InputObject)]
#[graphql(name = "CompleteRoutineInput")]
pub struct CompleteInput {
    routine_id: String,
    note: Option<String>,
    routine_store_root: Option<String>,
}
#[derive(InputObject)]
#[graphql(name = "SetRoutineStatusInput")]
pub struct StatusInput {
    routine_id: String,
    status: GraphqlRoutineStatus,
    routine_store_root: Option<String>,
}
#[derive(InputObject)]
#[graphql(name = "SetRoutineOverlapPolicyInput")]
pub struct OverlapInput {
    routine_id: String,
    overlap_policy: Option<GraphqlOverlapPolicy>,
    max_queued_runs: Option<i32>,
    max_concurrent_runs: Option<i32>,
    routine_store_root: Option<String>,
}
#[derive(InputObject)]
#[graphql(name = "DeleteRoutineInput")]
pub struct DeleteInput {
    routine_id: String,
    routine_store_root: Option<String>,
}
#[derive(SimpleObject)]
#[graphql(name = "RoutineError")]
pub struct RoutineError {
    code: String,
    message: String,
}
#[derive(SimpleObject)]
#[graphql(name = "RoutineListPayload")]
pub struct ListPayload {
    routines: Vec<Routine>,
    errors: Vec<RoutineError>,
}
#[derive(SimpleObject)]
#[graphql(name = "RoutineQueryPayload")]
pub struct QueryPayload {
    routine: Option<Routine>,
    errors: Vec<RoutineError>,
}
#[derive(SimpleObject)]
#[graphql(name = "RoutineMutationPayload")]
pub struct MutationPayload {
    accepted: bool,
    routine: Option<Routine>,
    diagnostics: Vec<String>,
    errors: Vec<RoutineError>,
}
fn error(code: &str, message: &str) -> async_graphql::Error {
    async_graphql::Error::new(message).extend_with(|_, ext| ext.set("code", code))
}
fn gate(
    ctx: &Context<'_>,
    create: bool,
    supplied_root: bool,
    scope: Scope,
) -> async_graphql::Result<()> {
    let principal = ctx.data::<RoutinePrincipal>().map_err(|_| {
        error(
            "UNAUTHENTICATED",
            "Routine creation requires a valid client credential",
        )
    })?;
    if principal.machine && !principal.authenticated {
        return Err(error(
            "UNAUTHENTICATED",
            "Routine creation requires a valid client credential",
        ));
    }
    if principal.machine && !create {
        return Err(error(
            "ROUTINE_UNAVAILABLE",
            "Only routine creation is available on this transport",
        ));
    }
    if supplied_root {
        return Err(error(
            "INVALID_ROUTINE",
            "Remote routines use server-managed stores",
        ));
    }
    if !principal.scope.allows(scope) {
        return Err(error("FORBIDDEN", "scope_insufficient"));
    }
    Ok(())
}
fn caller(ctx: &Context<'_>) -> async_graphql::Result<(Option<RegistryPrincipal>, bool)> {
    let authority = ctx.data::<RoutinePrincipal>()?;
    let authenticated = ctx
        .data_opt::<crate::console::ConsolePrincipal>()
        .is_some_and(|c| c.authenticated);
    let principal = ctx
        .data_opt::<RegistryPrincipal>()
        .filter(|p| p.locally_trusted || authenticated)
        .cloned();
    let trusted = principal.as_ref().is_some_and(|p| p.locally_trusted);
    if !trusted && !authenticated {
        return Err(error("UNAUTHENTICATED", "Routine owner identity required"));
    }
    let enforce_owner = !trusted && !authority.scope.allows(Scope::Admin);
    if enforce_owner && principal.as_ref().is_none_or(|p| p.id.trim().is_empty()) {
        return Err(error("UNAUTHENTICATED", "Routine owner identity required"));
    }
    Ok((principal, enforce_owner))
}
fn result(
    value: Result<RoutineMutationResult, RoutineServiceError>,
) -> async_graphql::Result<MutationPayload> {
    let value = value.map_err(|_| error("INVALID_ROUTINE", "routine operation failed"))?;
    Ok(MutationPayload {
        accepted: true,
        routine: Some(value.routine.try_into()?),
        diagnostics: value.diagnostics,
        errors: vec![],
    })
}
fn settings(
    policy: Option<GraphqlOverlapPolicy>,
    queued: Option<i32>,
    concurrent: Option<i32>,
) -> OverlapSettings {
    OverlapSettings {
        policy: policy.map(|p| p.raw().into()),
        max_queued_runs: queued.map(i64::from),
        max_concurrent_runs: concurrent.map(i64::from),
    }
}
/// Query roots for an explicitly mounted routine schema.
pub struct RoutineQuery(pub Arc<RoutineProvider>);
/// Mutation roots for an explicitly mounted routine schema.
pub struct RoutineMutation(pub Arc<RoutineProvider>);
#[Object]
impl RoutineQuery {
    async fn routines(
        &self,
        ctx: &Context<'_>,
        filter: Option<Filter>,
    ) -> async_graphql::Result<ListPayload> {
        let (principal, enforce_owner) = caller(ctx)?;
        gate(
            ctx,
            false,
            filter
                .as_ref()
                .is_some_and(|f| f.routine_store_root.is_some()),
            Scope::Read,
        )?;
        let filter = match filter {
            Some(filter) => RoutineFilter {
                status: filter.status.map(Into::into),
                workflow: filter.workflow_name,
                limit: Some(
                    filter
                        .limit
                        .map_or(RoutineFilter::MAX_LIMIT, |n| u32::try_from(n).unwrap_or(0)),
                ),
            },
            None => RoutineFilter {
                limit: Some(RoutineFilter::MAX_LIMIT),
                ..RoutineFilter::default()
            },
        };
        filter
            .validate()
            .map_err(|_| error("INVALID_ROUTINE", "invalid limit"))?;
        self.0
            .with_service_as(principal, enforce_owner, move |service| {
                let records = service
                    .list_filtered(&filter)
                    .map_err(|_| error("ROUTINE_IO_FAILURE", "routine list failed"))?;
                let routines = records
                    .into_iter()
                    .map(TryInto::try_into)
                    .collect::<async_graphql::Result<Vec<_>>>()?;
                Ok(ListPayload {
                    routines,
                    errors: vec![],
                })
            })
            .await
    }
    async fn routine(
        &self,
        ctx: &Context<'_>,
        routine_id: String,
        routine_store_root: Option<String>,
    ) -> async_graphql::Result<QueryPayload> {
        let (principal, enforce_owner) = caller(ctx)?;
        gate(ctx, false, routine_store_root.is_some(), Scope::Read)?;
        self.0
            .with_service_as(principal, enforce_owner, move |service| {
                let record = service
                    .get(&routine_id)
                    .map_err(|_| error("INVALID_ROUTINE", "routine not found"))?;
                Ok(QueryPayload {
                    routine: Some(record.try_into()?),
                    errors: vec![],
                })
            })
            .await
    }
}
#[Object]
impl RoutineMutation {
    async fn create_routine(
        &self,
        ctx: &Context<'_>,
        input: CreateInput,
    ) -> async_graphql::Result<MutationPayload> {
        gate(
            ctx,
            true,
            input.event_root.is_some() || input.routine_store_root.is_some(),
            Scope::Operate,
        )?;
        let schedule = match (input.schedule, input.every) {
            (Some(s), None) => s,
            (None, Some(e)) => noko_cron::expression_every(&e)
                .map_err(|_| error("INVALID_ROUTINE", "invalid interval"))?,
            _ => {
                return Err(error(
                    "INVALID_ROUTINE",
                    "provide exactly one of schedule or every",
                ));
            }
        };
        let now = SystemClock.now();
        let overlap = settings(
            input.overlap_policy,
            input.max_queued_runs,
            input.max_concurrent_runs,
        );
        let record = RoutineRecord {
            id: uuid::Uuid::new_v4().to_string(),
            name: input.name,
            task: input.task,
            schedule,
            workflow: input.workflow_name,
            bot_id: input.bot_id,
            remote: None,
            completion_criteria: input.completion_criteria,
            timezone: input.timezone,
            deactivate_workflow_on_completion: input
                .deactivate_workflow_on_completion
                .unwrap_or(false),
            overlap: if overlap == OverlapSettings::default() {
                None
            } else {
                Some(overlap)
            },
            instruction: input.instruction,
            status: RoutineStatus::Active,
            completed_at: None,
            completion_note: None,
            last_run_at: None,
            run_count: 0,
            created_at: now,
            updated_at: now,
        };
        let principal = ctx
            .data_opt::<RegistryPrincipal>()
            .filter(|p| {
                p.locally_trusted
                    || ctx
                        .data_opt::<crate::console::ConsolePrincipal>()
                        .is_some_and(|c| c.authenticated)
            })
            .cloned();
        self.0
            .with_service_as(principal, false, move |service| {
                result(service.create(record))
            })
            .await
    }
    async fn complete_routine(
        &self,
        ctx: &Context<'_>,
        input: CompleteInput,
    ) -> async_graphql::Result<MutationPayload> {
        let (principal, enforce_owner) = caller(ctx)?;
        gate(
            ctx,
            false,
            input.routine_store_root.is_some(),
            Scope::Operate,
        )?;
        self.0
            .with_service_as(principal, enforce_owner, move |service| {
                result(service.complete_with_note(&input.routine_id, input.note))
            })
            .await
    }
    async fn set_routine_status(
        &self,
        ctx: &Context<'_>,
        input: StatusInput,
    ) -> async_graphql::Result<MutationPayload> {
        let (principal, enforce_owner) = caller(ctx)?;
        gate(
            ctx,
            false,
            input.routine_store_root.is_some(),
            Scope::Operate,
        )?;
        self.0
            .with_service_as(principal, enforce_owner, move |service| {
                result(service.set_status(&input.routine_id, input.status.into()))
            })
            .await
    }
    async fn set_routine_overlap_policy(
        &self,
        ctx: &Context<'_>,
        input: OverlapInput,
    ) -> async_graphql::Result<MutationPayload> {
        let (principal, enforce_owner) = caller(ctx)?;
        gate(
            ctx,
            false,
            input.routine_store_root.is_some(),
            Scope::Operate,
        )?;
        let settings = settings(
            input.overlap_policy,
            input.max_queued_runs,
            input.max_concurrent_runs,
        );
        self.0
            .with_service_as(principal, enforce_owner, move |service| {
                result(service.set_overlap(&input.routine_id, &settings))
            })
            .await
    }
    async fn delete_routine(
        &self,
        ctx: &Context<'_>,
        input: DeleteInput,
    ) -> async_graphql::Result<MutationPayload> {
        let (principal, enforce_owner) = caller(ctx)?;
        gate(
            ctx,
            false,
            input.routine_store_root.is_some(),
            Scope::Operate,
        )?;
        self.0
            .with_service_as(principal, enforce_owner, move |service| {
                result(service.delete(&input.routine_id))
            })
            .await
    }
}
