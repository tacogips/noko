//! Authenticated, bounded distributed worker transport.
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::Arc,
};

use async_graphql::async_trait::async_trait;
use axum::{body::Body, response::Response};
use chrono::{Duration, Utc};
use http::{HeaderValue, StatusCode, header};
use noko_clock::Clock;
use noko_distributed::{
    controller::{ControllerError, FileJobController},
    model::{Job, JobEvent, JobOutcome, JobRequest, JobResult, LeaseCredentials, ReturnedArtifact},
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::Semaphore;
use tokio_util::{sync::CancellationToken, task::AbortOnDropHandle};
use zeroize::Zeroizing;

use crate::{
    AdditionalRequest, AdditionalRoutes, Route,
    api_keys::{ApiKeyRecord, ApiKeyStore, KeyPurpose},
};

const LIMIT: usize = 2 * 1024 * 1024;
const WORKER_CREDENTIAL_CHECKS: usize = 8;

/// Consumer of authenticated worker capability snapshots.
pub type ObservationSink = dyn Fn(&str, &Value) + Send + Sync;

/// A configured worker and its controller-owned placement authority.
#[derive(Clone)]
pub struct WorkerPolicy {
    pub id: String,
    pub groups: BTreeSet<String>,
    pub max_capacity: u32,
}

/// Worker endpoint backed by persistent keys and a file controller.
pub struct WorkerRoutes {
    controller: Arc<FileJobController>,
    keys: Arc<ApiKeyStore>,
    clock: Arc<dyn Clock>,
    workers: BTreeMap<String, WorkerPolicy>,
    lease: Duration,
    observation_sink: Option<Arc<ObservationSink>>,
    credential_checks: Arc<Semaphore>,
}

impl WorkerRoutes {
    /// Reject ambiguous identities and invalid policy before mounting the route.
    pub fn new(
        controller: Arc<FileJobController>,
        keys: Arc<ApiKeyStore>,
        clock: Arc<dyn Clock>,
        workers: Vec<WorkerPolicy>,
        lease_seconds: i64,
    ) -> Result<Self, &'static str> {
        let mut configured = BTreeMap::new();
        if !(3..=3600).contains(&lease_seconds) || workers.is_empty() {
            return Err("invalid_worker_configuration");
        }
        for worker in workers {
            if worker.id.is_empty()
                || !(1..=1024).contains(&worker.max_capacity)
                || configured.insert(worker.id.clone(), worker).is_some()
            {
                return Err("invalid_worker_configuration");
            }
        }
        Ok(Self {
            controller,
            keys,
            clock,
            workers: configured,
            lease: Duration::seconds(lease_seconds),
            observation_sink: None,
            credential_checks: Arc::new(Semaphore::new(WORKER_CREDENTIAL_CHECKS)),
        })
    }

    /// Supply a host consumer for worker capability observations.
    #[must_use]
    pub fn with_observation_sink(mut self, sink: Arc<ObservationSink>) -> Self {
        self.observation_sink = Some(sink);
        self
    }

    fn publish(&self, worker: &WorkerPolicy, observation: Option<Value>) -> Result<(), Failure> {
        if let Some(observation) = observation {
            let sink = self.observation_sink.as_ref().ok_or(Failure::Invalid)?;
            sink(&worker.id, &observation);
        }
        Ok(())
    }

    async fn authenticate(
        &self,
        bearer: &str,
        cancelled: &CancellationToken,
    ) -> Result<Option<ApiKeyRecord>, ()> {
        if cancelled.is_cancelled() {
            return Err(());
        }
        let permit = Arc::clone(&self.credential_checks)
            .try_acquire_owned()
            .map_err(|_| ())?;
        let keys = Arc::clone(&self.keys);
        let clock = Arc::clone(&self.clock);
        let token = Zeroizing::new(bearer.to_owned());
        let work = AbortOnDropHandle::new(tokio::task::spawn_blocking(move || {
            // A started verification retains admission until the store call
            // returns. A cancelled queued verification is aborted on drop.
            let _permit = permit;
            keys.verify(&token, KeyPurpose::Worker, None, clock.now())
        }));
        tokio::select! {
            biased;
            () = cancelled.cancelled() => Err(()),
            result = work => result.map_err(|_| ())?.map_err(|_| ()),
        }
    }

    async fn dispatch(&self, message: Request, worker: &WorkerPolicy) -> Result<Reply, Failure> {
        let mut reply = Reply {
            registration: None,
            job: None,
            lease_duration_seconds: self.lease.num_seconds() as f64,
        };
        match message {
            Request::Register {
                capacity,
                capabilities,
                environment,
                addon_executables,
                traits,
            } => {
                if capacity == 0 || capacity > worker.max_capacity || traits.len() > 512 {
                    return Err(Failure::Invalid);
                }
                refresh(
                    Some(capabilities.clone()),
                    Some(environment.clone()),
                    Some(addon_executables.clone()),
                    Some(0.0),
                    0.0,
                )?;
                if (!capabilities.is_empty()
                    || !environment.is_empty()
                    || !addon_executables.is_empty()
                    || !traits.is_empty())
                    && self.observation_sink.is_none()
                {
                    return Err(Failure::Invalid);
                }
                let incarnation = self
                    .controller
                    .register_with_groups(
                        &worker.id,
                        capacity,
                        worker.groups.iter().cloned().collect(),
                    )
                    .await?;
                let registration = Registration {
                    worker_id: worker.id.clone(),
                    incarnation,
                    groups: worker.groups.clone(),
                    capacity,
                    capabilities,
                    environment,
                    addon_executables,
                    capabilities_observed_at: None,
                    traits,
                };
                if self.observation_sink.is_some() {
                    let observation =
                        serde_json::to_value(&registration).map_err(|_| Failure::Invalid)?;
                    self.publish(worker, Some(observation))?;
                }
                reply.registration = Some(registration);
            }
            Request::Claim {
                registration,
                wire_format,
                capabilities,
                environment,
                addon_executables,
                capabilities_observed_at,
            } => {
                validate_registration(&registration, worker)?;
                let observation = refresh(
                    capabilities,
                    environment,
                    addon_executables,
                    capabilities_observed_at,
                    self.clock.now().timestamp_millis() as f64 / 1000.0 - 978_307_200.0,
                )?;
                if observation.is_some() && self.observation_sink.is_none() {
                    return Err(Failure::Invalid);
                }
                let selected = self
                    .controller
                    .claim_projected(&worker.id, &registration.incarnation, self.lease, |job| {
                        let mut wire = WireJob::from(job.clone());
                        match wire_format {
                            Some(ClaimWire::NativeRustV1) if job.request.supports_native_wire() => {
                                wire.payload = serde_json::to_value(&job.request).ok()?;
                            }
                            None => {
                                let JobRequest::Raw(raw) = &job.request else {
                                    return None;
                                };
                                let envelope: LegacyEnvelope =
                                    serde_json::from_value(raw.clone()).ok()?;
                                if envelope
                                    .target
                                    .worker_id
                                    .as_ref()
                                    .is_some_and(|id| id != &worker.id)
                                    || envelope
                                        .target
                                        .group
                                        .as_ref()
                                        .is_some_and(|group| !worker.groups.contains(group))
                                    || !envelope.payload.valid()
                                {
                                    return None;
                                }
                                wire.target = raw.get("target")?.clone();
                                wire.payload = raw.get("payload")?.clone();
                            }
                            _ => return None,
                        }
                        let projected = Reply {
                            registration: None,
                            job: Some(wire),
                            lease_duration_seconds: self.lease.num_seconds() as f64,
                        };
                        if serde_json::to_vec(&projected).ok()?.len() > LIMIT {
                            return None;
                        }
                        projected.job
                    })
                    .await?;
                reply.job = selected.map(|(_, wire)| wire);
                self.publish(worker, observation)?;
            }
            Request::Renew {
                registration,
                job_id,
                lease_token,
                capabilities,
                environment,
                addon_executables,
                capabilities_observed_at,
            } => {
                let credentials = credentials(&registration, worker, lease_token)?;
                let observation = refresh(
                    capabilities,
                    environment,
                    addon_executables,
                    capabilities_observed_at,
                    self.clock.now().timestamp_millis() as f64 / 1000.0 - 978_307_200.0,
                )?;
                if observation.is_some() && self.observation_sink.is_none() {
                    return Err(Failure::Invalid);
                }
                self.controller
                    .renew(&job_id, &credentials, self.lease)
                    .await?;
                self.publish(worker, observation)?;
            }
            Request::Events {
                registration,
                job_id,
                lease_token,
                events,
            } => {
                let credentials = credentials(&registration, worker, lease_token)?;
                let events = events
                    .into_iter()
                    .map(WireEvent::into_event)
                    .collect::<Result<Vec<_>, _>>()?;
                self.controller
                    .append_events(&job_id, &credentials, &events)
                    .await?;
            }
            Request::Complete {
                registration,
                job_id,
                lease_token,
                result,
            } => {
                let credentials = credentials(&registration, worker, lease_token)?;
                self.controller
                    .complete(&job_id, &credentials, result.try_into()?)
                    .await?;
                if let Some(job) = self
                    .controller
                    .list_jobs()
                    .await?
                    .into_iter()
                    .find(|job| job.id == job_id)
                {
                    let mut wire = WireJob::from(job);
                    wire.payload = json!({});
                    reply.job = Some(wire);
                }
            }
            Request::Stopped {
                registration,
                job_id,
                lease_token,
            } => {
                let credentials = credentials(&registration, worker, lease_token)?;
                self.controller
                    .acknowledge_stopped(&job_id, &credentials)
                    .await?;
            }
        }
        Ok(reply)
    }
}

#[async_trait]
impl AdditionalRoutes for WorkerRoutes {
    async fn handle(&self, request: AdditionalRequest<'_>) -> Option<Response> {
        if request.admission.route != Route::Worker {
            return None;
        }
        if request.headers.contains_key(header::ORIGIN) {
            return Some(failure(StatusCode::FORBIDDEN, "unauthorized_worker"));
        }
        if request.body.len() > LIMIT {
            return Some(failure(StatusCode::PAYLOAD_TOO_LARGE, "message_too_large"));
        }
        if !crate::json_type(
            request
                .headers
                .get(header::CONTENT_TYPE)
                .and_then(|h| h.to_str().ok()),
        ) {
            return Some(failure(StatusCode::UNSUPPORTED_MEDIA_TYPE, "json_required"));
        }
        let Some(token) = request.admission.bearer else {
            return Some(failure(StatusCode::FORBIDDEN, "unauthorized_worker"));
        };
        let record = match self.authenticate(token, &request.cancelled).await {
            Ok(Some(record)) => record,
            Ok(None) => return Some(failure(StatusCode::FORBIDDEN, "unauthorized_worker")),
            Err(()) => {
                return Some(failure(
                    StatusCode::SERVICE_UNAVAILABLE,
                    "controller_unavailable",
                ));
            }
        };
        // Waiting on the store lock can outlast the expiry in this snapshot.
        if record
            .expires_at
            .is_some_and(|expiry| self.clock.now() >= expiry)
        {
            return Some(failure(StatusCode::FORBIDDEN, "unauthorized_worker"));
        }
        let Some(worker) = record
            .worker_id
            .as_ref()
            .and_then(|id| self.workers.get(id))
        else {
            return Some(failure(StatusCode::FORBIDDEN, "unauthorized_worker"));
        };
        let Ok(message) = serde_json::from_slice::<Request>(&request.body) else {
            return Some(failure(StatusCode::BAD_REQUEST, "invalid_request"));
        };
        Some(match self.dispatch(message, worker).await {
            Ok(reply) => match serde_json::to_vec(&reply) {
                Ok(body) if body.len() <= LIMIT => response(StatusCode::OK, body),
                Ok(_) => failure(StatusCode::PAYLOAD_TOO_LARGE, "message_too_large"),
                Err(_) => failure(StatusCode::SERVICE_UNAVAILABLE, "controller_unavailable"),
            },
            Err(Failure::Invalid) => failure(StatusCode::BAD_REQUEST, "invalid_request"),
            Err(Failure::Controller(
                ControllerError::StaleWorker
                | ControllerError::StaleLease
                | ControllerError::ConflictingResult
                | ControllerError::ConflictingJob,
            )) => failure(StatusCode::CONFLICT, "execution_conflict"),
            Err(Failure::Controller(ControllerError::NotFound)) => {
                failure(StatusCode::NOT_FOUND, "unknown_job")
            }
            Err(Failure::Controller(ControllerError::InvalidJob)) => {
                failure(StatusCode::BAD_REQUEST, "invalid_request")
            }
            Err(Failure::Controller(_)) => {
                failure(StatusCode::SERVICE_UNAVAILABLE, "controller_unavailable")
            }
        })
    }
}

#[cfg(all(test, unix))]
mod auth_tests;

fn response(status: StatusCode, body: Vec<u8>) -> Response {
    let mut response = Response::new(Body::from(body));
    *response.status_mut() = status;
    response.headers_mut().insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/json"),
    );
    response
        .headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}
fn failure(status: StatusCode, code: &'static str) -> Response {
    response(status, json!({"error":code}).to_string().into_bytes())
}

enum Failure {
    Invalid,
    Controller(ControllerError),
}
impl From<ControllerError> for Failure {
    fn from(value: ControllerError) -> Self {
        Self::Controller(value)
    }
}
fn validate_registration(reg: &Registration, worker: &WorkerPolicy) -> Result<(), Failure> {
    if reg.worker_id != worker.id
        || reg.groups != worker.groups
        || reg.capacity == 0
        || reg.capacity > worker.max_capacity
        || reg.incarnation.is_empty()
        || reg.traits.len() > 512
    {
        return Err(Failure::Invalid);
    }
    refresh(
        Some(reg.capabilities.clone()),
        Some(reg.environment.clone()),
        Some(reg.addon_executables.clone()),
        Some(0.0),
        0.0,
    )?;
    Ok(())
}
fn credentials(
    reg: &Registration,
    worker: &WorkerPolicy,
    token: String,
) -> Result<LeaseCredentials, Failure> {
    validate_registration(reg, worker)?;
    if token.is_empty() {
        return Err(Failure::Invalid);
    }
    Ok(LeaseCredentials {
        worker_id: worker.id.clone(),
        incarnation: reg.incarnation.clone(),
        token,
    })
}

fn refresh(
    capabilities: Option<Vec<Capability>>,
    environment: Option<BTreeMap<String, bool>>,
    addon_executables: Option<BTreeMap<String, bool>>,
    observed_at: Option<f64>,
    now: f64,
) -> Result<Option<Value>, Failure> {
    if capabilities.is_none()
        && environment.is_none()
        && addon_executables.is_none()
        && observed_at.is_none()
    {
        return Ok(None);
    }
    let (Some(mut capabilities), Some(environment), Some(addon_executables), Some(mut observed_at)) =
        (capabilities, environment, addon_executables, observed_at)
    else {
        return Err(Failure::Invalid);
    };
    let unique: BTreeSet<_> = capabilities.iter().map(|c| &c.backend).collect();
    if !observed_at.is_finite()
        || capabilities.len() > 8
        || unique.len() != capabilities.len()
        || environment.len() > 512
        || addon_executables.len() > 512
        || environment.keys().any(|key| {
            key.is_empty()
                || !key.bytes().enumerate().all(|(i, b)| {
                    b == b'_' || b.is_ascii_alphabetic() || (i > 0 && b.is_ascii_digit())
                })
        })
        || addon_executables
            .keys()
            .any(|key| key.is_empty() || key.len() > 256)
    {
        return Err(Failure::Invalid);
    }
    let lead = observed_at - now;
    if lead > 30.0 {
        return Ok(None);
    }
    let adjustment = lead.max(0.0);
    observed_at -= adjustment;
    for capability in &mut capabilities {
        if let Some(at) = &mut capability.observed_at {
            *at -= adjustment;
        }
    }
    Ok(Some(
        json!({"capabilities": capabilities, "environment": environment, "addonExecutables": addon_executables, "capabilitiesObservedAt": observed_at}),
    ))
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Registration {
    worker_id: String,
    incarnation: String,
    groups: BTreeSet<String>,
    capacity: u32,
    #[serde(default)]
    capabilities: Vec<Capability>,
    #[serde(default)]
    environment: BTreeMap<String, bool>,
    #[serde(default)]
    addon_executables: BTreeMap<String, bool>,
    #[serde(default)]
    capabilities_observed_at: Option<f64>,
    #[serde(default)]
    traits: Vec<String>,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Capability {
    backend: String,
    source: String,
    observed_at: Option<f64>,
    availability: String,
    authentication: String,
    version: Option<String>,
    models: Option<Vec<String>>,
    required_environment: BTreeMap<String, bool>,
    required_environment_alternatives: Option<Vec<Vec<String>>>,
    executable_available: Option<bool>,
    failures: Vec<String>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
enum ClaimWire {
    NativeRustV1,
}

// Minimal fully decoded subset of RielaCore DistributedNodeRequest / addon invocation.
// Additional Swift variants are deliberately declined rather than guessed.
#[allow(dead_code)]
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LegacyEnvelope {
    target: LegacyTarget,
    payload: LegacyRequest,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct LegacyTarget {
    worker_id: Option<String>,
    group: Option<String>,
}
#[allow(dead_code)]
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct LegacyRequest {
    invocation: LegacyInvocation,
    workspace: String,
    timeout_seconds: f64,
    exports: Option<Vec<String>>,
}
impl LegacyRequest {
    fn valid(&self) -> bool {
        !self.workspace.is_empty()
            && self.timeout_seconds.is_finite()
            && self.timeout_seconds > 0.0
            && match &self.invocation {
                LegacyInvocation::Addon(arg) => arg
                    .value
                    .attachments
                    .as_ref()
                    .is_none_or(BTreeMap::is_empty),
            }
    }
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
enum LegacyInvocation {
    Addon(LegacyAddonArgument),
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LegacyAddonArgument {
    #[serde(rename = "_0")]
    value: LegacyAddonInput,
}
#[allow(dead_code)]
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct LegacyAddonInput {
    workflow_id: String,
    step_id: String,
    node_id: String,
    addon: LegacyAddonRef,
    variables: Option<BTreeMap<String, Value>>,
    resolved_input_payload: Option<BTreeMap<String, Value>>,
    attachments: Option<BTreeMap<String, Value>>,
    memory_history_retentions: Option<BTreeMap<String, i64>>,
}
#[allow(dead_code)]
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct LegacyAddonRef {
    name: String,
    version: Option<String>,
    config: Option<BTreeMap<String, Value>>,
    env: Option<BTreeMap<String, Value>>,
    inputs: Option<BTreeMap<String, Value>>,
}
#[derive(Deserialize)]
#[serde(
    tag = "operation",
    rename_all = "camelCase",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
enum Request {
    Register {
        capacity: u32,
        #[serde(default)]
        capabilities: Vec<Capability>,
        #[serde(default)]
        environment: BTreeMap<String, bool>,
        #[serde(default)]
        addon_executables: BTreeMap<String, bool>,
        #[serde(default)]
        traits: Vec<String>,
    },
    Claim {
        registration: Registration,
        #[serde(default)]
        wire_format: Option<ClaimWire>,
        #[serde(default)]
        capabilities: Option<Vec<Capability>>,
        #[serde(default)]
        environment: Option<BTreeMap<String, bool>>,
        #[serde(default)]
        addon_executables: Option<BTreeMap<String, bool>>,
        #[serde(default)]
        capabilities_observed_at: Option<f64>,
    },
    Renew {
        registration: Registration,
        job_id: String,
        lease_token: String,
        #[serde(default)]
        capabilities: Option<Vec<Capability>>,
        #[serde(default)]
        environment: Option<BTreeMap<String, bool>>,
        #[serde(default)]
        addon_executables: Option<BTreeMap<String, bool>>,
        #[serde(default)]
        capabilities_observed_at: Option<f64>,
    },
    Events {
        registration: Registration,
        job_id: String,
        lease_token: String,
        events: Vec<WireEvent>,
    },
    Complete {
        registration: Registration,
        job_id: String,
        lease_token: String,
        result: WireResult,
    },
    Stopped {
        registration: Registration,
        job_id: String,
        lease_token: String,
    },
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct WireResult {
    outcome: JobOutcome,
    payload: Value,
    failure: Option<WireFailure>,
    #[serde(default)]
    artifacts: Option<Vec<WireArtifact>>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct WireFailure {
    code: String,
    message: String,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct WireArtifact {
    path: String,
    data: String,
    sha256: String,
}
impl TryFrom<WireResult> for JobResult {
    type Error = Failure;
    fn try_from(value: WireResult) -> Result<Self, Failure> {
        use base64::Engine as _;
        Ok(Self {
            outcome: value.outcome,
            output: value.payload,
            error: value.failure.map(|f| format!("{}: {}", f.code, f.message)),
            artifacts: value
                .artifacts
                .unwrap_or_default()
                .into_iter()
                .map(|a| {
                    Ok(ReturnedArtifact {
                        path: a.path,
                        bytes: base64::engine::general_purpose::STANDARD
                            .decode(a.data)
                            .map_err(|_| Failure::Invalid)?,
                        digest: a.sha256,
                    })
                })
                .collect::<Result<Vec<_>, Failure>>()?,
        })
    }
}
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Reply {
    registration: Option<Registration>,
    job: Option<WireJob>,
    lease_duration_seconds: f64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct WireEvent {
    sequence: u64,
    event: WireBackendEvent,
}
#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct WireBackendEvent {
    provider: String,
    event_type: String,
    channel: Option<String>,
    content_delta: Option<String>,
    content_snapshot: Option<String>,
    is_delta: bool,
    tool_name: Option<String>,
    usage: Option<Value>,
    metadata: Option<Value>,
    sequence: Option<i64>,
    at: Option<f64>,
    backend_session_id: Option<String>,
    activity: Option<WireActivity>,
}
impl WireEvent {
    fn into_event(self) -> Result<JobEvent, Failure> {
        let seconds = self.event.at.unwrap_or(0.0) + 978_307_200.0;
        if !seconds.is_finite() || seconds < i64::MIN as f64 || seconds > i64::MAX as f64 {
            return Err(Failure::Invalid);
        }
        let timestamp =
            chrono::DateTime::<Utc>::from_timestamp(seconds as i64, 0).ok_or(Failure::Invalid)?;
        let kind = self.event.event_type.clone();
        let payload = serde_json::to_value(self.event).map_err(|_| Failure::Invalid)?;
        Ok(JobEvent {
            seq: self.sequence,
            kind,
            payload,
            timestamp,
        })
    }
}
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct WireJob {
    id: String,
    target: Value,
    payload: Value,
    status: noko_distributed::model::JobStatus,
    lease: Option<WireLease>,
}
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct WireLease {
    worker_id: String,
    incarnation: String,
    token: String,
    expires_at: f64,
}
impl From<Job> for WireJob {
    fn from(job: Job) -> Self {
        let (target, payload) = match job.request {
            JobRequest::Raw(payload) => (json!({}), payload),
            JobRequest::Typed(node) => (
                serde_json::to_value(&node.placement.target).unwrap_or_else(|_| json!({})),
                json!({}),
            ),
        };
        let lease = job.lease.map(|lease| WireLease {
            worker_id: lease.worker_id,
            incarnation: lease.incarnation,
            token: lease.token,
            expires_at: lease.expires_at.timestamp_millis() as f64 / 1000.0 - 978_307_200.0,
        });
        Self {
            id: job.id,
            target,
            payload,
            status: job.status,
            lease,
        }
    }
}

// Swift's synthesized Codable representation uses a case key and labeled payload.
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
enum WireActivity {
    Message {
        #[serde(rename = "messageId")]
        message_id: Option<String>,
        text: String,
        replace: bool,
    },
    Thought {
        text: String,
    },
    ToolCall {
        #[serde(rename = "_0")]
        value: WireToolCall,
    },
    Plan {
        #[serde(rename = "planId")]
        plan_id: String,
        entries: Vec<WirePlanEntry>,
    },
    PlanRemoved {
        #[serde(rename = "planId")]
        plan_id: String,
    },
    Mode {
        #[serde(rename = "modeId")]
        mode_id: String,
    },
    Commands {
        names: Vec<String>,
    },
    ConfigOptions {
        options: Vec<BTreeMap<String, Value>>,
    },
    SessionInfo {
        title: Option<String>,
    },
    Usage {
        #[serde(rename = "_0")]
        value: BTreeMap<String, Value>,
    },
    Notice {
        severity: String,
        title: String,
        description: Option<String>,
    },
    Subagent {
        #[serde(rename = "subSessionId")]
        sub_session_id: String,
        title: Option<String>,
        state: Option<String>,
    },
    Stop {
        #[serde(rename = "stopReason")]
        stop_reason: String,
        limited: bool,
        #[serde(rename = "limitedResetAt")]
        limited_reset_at: Option<f64>,
    },
    ReportedModel {
        #[serde(rename = "_0")]
        value: String,
    },
    Other {
        #[serde(rename = "updateKind")]
        update_kind: String,
    },
}
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct WireToolCall {
    tool_call_id: String,
    title: Option<String>,
    tool_kind: Option<String>,
    status: Option<String>,
    locations: Option<Vec<WireLocation>>,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct WireLocation {
    path: String,
    line: Option<i64>,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct WirePlanEntry {
    content: String,
    status: String,
    priority: String,
}
