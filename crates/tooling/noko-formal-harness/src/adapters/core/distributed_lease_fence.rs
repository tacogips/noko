use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use chrono::{DateTime, Utc};
use noko_distributed::{
    fence::{self, CompletionDecision, FenceError, StopDecision},
    model::{
        Job, JobOutcome, JobRequest, JobResult, JobStatus, Lease, LeaseCredentials,
        ReturnedArtifact,
    },
    store::archive_eligible,
};
use serde_json::{Value, json};
const MODULE: &str = "Core.DistributedLeaseFence";
macro_rules! entry {
    ($name:literal, $kind:expr) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: $kind,
        }
    };
}
macro_rules! helper {
    ($name:literal) => {
        AdapterKind::Exempt(Exemption::ModelHelper { covered_by: $name })
    };
}
macro_rules! hook {
    ($item:literal, $why:literal) => {
        AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-distributed",
            item: $item,
            why: $why,
        })
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    entry!("isTerminal", AdapterKind::Direct { call: terminal }),
    entry!("matchesLease", helper!("decideComplete")),
    entry!(
        "decideComplete",
        AdapterKind::Direct {
            call: complete_decision
        }
    ),
    entry!(
        "decideAckStopped",
        AdapterKind::Direct { call: ack_decision }
    ),
    entry!("cancelJob", AdapterKind::Direct { call: cancel }),
    entry!("expireLease", AdapterKind::Direct { call: expire }),
    entry!(
        "ackStopped",
        hook!(
            "noko_distributed::controller::Controller::acknowledge_stopped",
            "noko_distributed::controller::Controller::acknowledge_stopped calls the public fence::decide_acknowledge_stopped and updates stopped_at in a transaction; exposing the full modeled transition requires separating persistence from that transition."
        )
    ),
    entry!(
        "complete",
        hook!(
            "noko_distributed::controller::Controller::complete",
            "noko_distributed::controller::Controller::complete calls the public fence::decide_complete and transactionally changes status and result and materializes artifacts; exposing the complete modeled transition requires separating those effects."
        )
    ),
    entry!(
        "selectForArchiveEligible",
        AdapterKind::Direct { call: archive }
    ),
    entry!("expectedJobIds", helper!("provesCancellationStopped")),
    entry!("jobProvesStopped", helper!("provesCancellationStopped")),
    entry!(
        "provesCancellationStopped",
        AdapterKind::Direct { call: proof }
    ),
    entry!("validExports", helper!("decideComplete")),
    entry!(
        "canClaim",
        hook!(
            "noko_distributed::controller::Controller::claim_projected",
            "noko_distributed::controller::Controller::claim_projected checks worker incarnation, mutates expired leases and counts capacity inside a transaction; a pure claim predicate requires separating those reads and mutations."
        )
    ),
];
fn field<'a>(v: &'a Value, k: &str) -> Result<&'a Value, AdapterError> {
    v.get(k).ok_or_else(|| AdapterError::Decode(k.into()))
}
fn nat(v: &Value) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(v).map_err(|e| AdapterError::Decode(e.to_string()))
}
fn id(v: &Value) -> Result<String, AdapterError> {
    Ok(nat(v)?.to_string())
}
fn time(v: &Value) -> Result<DateTime<Utc>, AdapterError> {
    let n = i64::try_from(nat(v)?).map_err(|_| AdapterError::Domain("time".into()))?;
    DateTime::from_timestamp(n, 0).ok_or_else(|| AdapterError::Domain("time".into()))
}
fn boolean(v: &Value, k: &str) -> Result<bool, AdapterError> {
    field(v, k)?
        .as_bool()
        .ok_or_else(|| AdapterError::Decode(k.into()))
}
fn status(v: &Value) -> Result<JobStatus, AdapterError> {
    match field(v, "kind")?.as_str() {
        Some("queued") => Ok(JobStatus::Queued),
        Some("leased") => Ok(JobStatus::Leased),
        Some("succeeded") => Ok(JobStatus::Succeeded),
        Some("failed") => Ok(JobStatus::Failed),
        Some("cancelled") => Ok(JobStatus::Cancelled),
        Some("lost") => Ok(JobStatus::Lost),
        _ => Err(AdapterError::Decode("status".into())),
    }
}
fn variant(s: &str) -> Value {
    json!({"kind":s,"fields":{}})
}
fn status_name(s: JobStatus) -> &'static str {
    match s {
        JobStatus::Queued => "queued",
        JobStatus::Leased => "leased",
        JobStatus::Succeeded => "succeeded",
        JobStatus::Failed => "failed",
        JobStatus::Cancelled => "cancelled",
        JobStatus::Lost => "lost",
    }
}
fn result(v: &Value, success: bool) -> JobResult {
    JobResult {
        outcome: if success {
            JobOutcome::Succeeded
        } else {
            JobOutcome::Failed
        },
        output: v.clone(),
        artifacts: vec![],
        error: None,
    }
}
fn job(v: &Value, success: bool) -> Result<Job, AdapterError> {
    let ids = field(v, "id")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("id".into()))?;
    if ids.len() != 2 {
        return Err(AdapterError::Decode("id".into()));
    }
    let l = field(v, "lease")?;
    let lease = if l.is_null() {
        None
    } else {
        Some(Lease {
            worker_id: id(field(l, "workerId")?)?,
            incarnation: id(field(l, "incarnation")?)?,
            token: id(field(l, "token")?)?,
            expires_at: time(field(l, "expiresAt")?)?,
        })
    };
    let stopped = field(v, "stoppedAt")?;
    let stopped_at = if stopped.is_null() {
        None
    } else {
        Some(time(stopped)?)
    };
    let r = field(v, "result")?;
    let result = if r.is_null() {
        None
    } else {
        Some(result(&json!(id(r)?), success))
    };
    Ok(Job {
        id: format!("{}/{}", id(&ids[0])?, id(&ids[1])?),
        status: status(field(v, "status")?)?,
        request: JobRequest::Raw(json!({})),
        lease,
        result,
        stopped_at,
        events: vec![],
        event_count: 0,
        archived: boolean(v, "archived")?,
    })
}
fn keys(v: &Value, names: &[&str]) -> Result<(), AdapterError> {
    crate::canon::exact_keys(v, names)
        .map(|_| ())
        .map_err(|e| AdapterError::Decode(e.to_string()))
}
fn terminal(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["_a"])?;
    Ok(json!(status(field(v, "_a")?)?.is_terminal()))
}
fn credentials(v: &Value) -> Result<LeaseCredentials, AdapterError> {
    Ok(LeaseCredentials {
        worker_id: id(field(v, "worker")?)?,
        incarnation: id(field(v, "incarnation")?)?,
        token: id(field(v, "token")?)?,
    })
}
fn complete_decision(v: &Value) -> Result<Value, AdapterError> {
    keys(
        v,
        &[
            "job",
            "worker",
            "currentIncarnation",
            "incarnation",
            "token",
            "now",
            "result",
            "success",
            "typed",
            "artifacts",
            "requested",
        ],
    )?;
    let success = boolean(v, "success")?;
    boolean(v, "typed")?;
    let artifacts = field(v, "artifacts")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("artifacts".into()))?;
    let requested = field(v, "requested")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("requested".into()))?;
    if !requested.is_empty()
        || (!artifacts.is_empty() && !field(field(v, "job")?, "result")?.is_null())
    {
        return Err(AdapterError::Domain(
            "requested exports must be empty; artifacts require a job without an existing result"
                .into(),
        ));
    }
    let j = job(field(v, "job")?, success)?;
    let mut r = result(&json!(id(field(v, "result")?)?), success);
    r.artifacts = artifacts
        .iter()
        .map(|a| {
            Ok(ReturnedArtifact {
                path: id(a)?,
                bytes: vec![],
                digest: String::new(),
            })
        })
        .collect::<Result<Vec<_>, AdapterError>>()?;
    let decision = match fence::decide_complete(
        &j,
        &credentials(v)?,
        &id(field(v, "currentIncarnation")?)?,
        time(field(v, "now")?)?,
        &r,
    ) {
        Ok(CompletionDecision::CommitNew(_)) => "commitNew",
        Ok(CompletionDecision::IdempotentReplay) => "idempotentReplay",
        Err(FenceError::ConflictingResult) => "conflictingResult",
        Err(FenceError::StaleWorker) => "staleWorker",
        Err(FenceError::StaleLease) => "staleLease",
        Err(FenceError::InvalidJob) => "invalidExports",
    };
    Ok(variant(decision))
}
fn ack_decision(v: &Value) -> Result<Value, AdapterError> {
    keys(
        v,
        &[
            "job",
            "worker",
            "currentIncarnation",
            "incarnation",
            "token",
        ],
    )?;
    let j = job(field(v, "job")?, true)?;
    let d = match fence::decide_acknowledge_stopped(
        &j,
        &credentials(v)?,
        &id(field(v, "currentIncarnation")?)?,
    ) {
        Ok(StopDecision::Record) => "ackRecorded",
        Ok(StopDecision::Idempotent) => "idempotentAck",
        Err(FenceError::StaleWorker) => "staleWorker",
        Err(FenceError::StaleLease) => "staleLease",
        Err(FenceError::ConflictingResult | FenceError::InvalidJob) => {
            return Err(AdapterError::Domain(
                "unexpected acknowledgement error".into(),
            ));
        }
    };
    Ok(variant(d))
}
fn mutate(v: &Value, expiry: bool) -> Result<Value, AdapterError> {
    if expiry {
        keys(v, &["job", "now"])?;
    } else {
        keys(v, &["job"])?;
    }
    let original = field(v, "job")?;
    let mut j = job(original, true)?;
    if expiry {
        fence::expire(&mut j, time(field(v, "now")?)?);
    } else {
        fence::cancel(&mut j);
    }
    let mut out = original.clone();
    out["status"] = variant(status_name(j.status));
    if j.lease.is_none() {
        out["lease"] = Value::Null;
    }
    Ok(out)
}
fn cancel(v: &Value) -> Result<Value, AdapterError> {
    mutate(v, false)
}
fn expire(v: &Value) -> Result<Value, AdapterError> {
    mutate(v, true)
}
fn archive(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["job"])?;
    Ok(json!(archive_eligible(&job(field(v, "job")?, true)?)))
}
struct ProofTree {
    root: tempfile::TempDir,
}
impl noko_distributed::stop_proof::SessionTreeReader for ProofTree {
    fn nested_child_session_ids<'a>(
        &'a self,
        _id: &'a noko_session::SessionId,
    ) -> noko_distributed::stop_proof::TreeFuture<'a, Vec<noko_session::SessionId>> {
        Box::pin(async { Ok(vec![]) })
    }
    fn load_strict_read_only<'a>(
        &'a self,
        id: &'a noko_session::SessionId,
    ) -> noko_distributed::stop_proof::TreeFuture<'a, noko_session::SessionSnapshot> {
        Box::pin(async move {
            let data = std::fs::read(self.root.path().join(id.as_str()))
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
            serde_json::from_slice(&data)
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
        })
    }
}
fn proof(v: &Value) -> Result<Value, AdapterError> {
    use noko_session::{
        ExecutionId, ExecutionStatus, SessionId, SessionSnapshot, SessionStatus, StepExecution,
    };
    use noko_workflow::model::{NodeId, StepId, WorkflowId};
    use std::collections::{BTreeMap, BTreeSet};
    keys(v, &["expected", "ownedJobs"])?;
    let expected = field(v, "expected")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("expected".into()))?;
    let owned = field(v, "ownedJobs")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("ownedJobs".into()))?;
    let session = SessionId::new("1").map_err(|e| AdapterError::Domain(e.to_string()))?;
    let workflow = WorkflowId::new("flow").map_err(|e| AdapterError::Domain(e.to_string()))?;
    let step = StepId::new("remote").map_err(|e| AdapterError::Domain(e.to_string()))?;
    let node = NodeId::new("node").map_err(|e| AdapterError::Domain(e.to_string()))?;
    let now = DateTime::from_timestamp(0, 0).ok_or_else(|| AdapterError::Domain("time".into()))?;
    let mut executions = Vec::new();
    for pair in expected {
        let p = pair
            .as_array()
            .ok_or_else(|| AdapterError::Decode("expected id".into()))?;
        if p.len() != 2 || id(&p[0])? != "1" {
            return Err(AdapterError::Domain("expected session must be 1".into()));
        }
        executions.push(StepExecution {
            execution_id: ExecutionId::new(id(&p[1])?)
                .map_err(|e| AdapterError::Domain(e.to_string()))?,
            step_id: step.clone(),
            node_id: node.clone(),
            attempt: 1,
            status: ExecutionStatus::Running,
            failure_kind: None,
            failure_reason: None,
            input_snapshot: json!({}),
            accepted_output: None,
            output_digest: None,
            started_at: now,
            completed_at: None,
            tokens: 0,
            cost: 0,
            duration_ms: 0,
            backend: None,
            metadata: json!({}),
        });
    }
    let snapshot = SessionSnapshot {
        session_id: session.clone(),
        root_session_id: session.clone(),
        parent_session_id: None,
        workflow_id: workflow.clone(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions,
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let mut jobs = owned
        .iter()
        .map(|j| job(j, true))
        .collect::<Result<Vec<_>, _>>()?;
    if jobs.iter().any(|j| !j.id.starts_with("1/")) {
        return Err(AdapterError::Domain("owned session must be 1".into()));
    }
    let root = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let tree = ProofTree { root };
    let data = serde_json::to_vec(&snapshot).map_err(|e| AdapterError::Rust(e.to_string()))?;
    std::fs::write(tree.root.path().join("1"), data)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let remote = BTreeMap::from([(workflow, BTreeSet::from([step]))]);
    let runtime = tokio::runtime::Builder::new_current_thread()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let proved = runtime
        .block_on(noko_distributed::stop_proof::proves_cancellation_stopped(
            &session, now, &remote, &tree, &mut jobs,
        ))
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(proved))
}
