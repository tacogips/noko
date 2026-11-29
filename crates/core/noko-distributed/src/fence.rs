//! Pure lease decisions, independent of persistence or artifact writes.
use crate::{
    artifact::{ValidatedArtifact, validate_artifacts},
    model::{Job, JobResult, JobStatus, LeaseCredentials},
};
use chrono::{DateTime, Utc};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FenceError {
    StaleWorker,
    StaleLease,
    ConflictingResult,
    InvalidJob,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CompletionDecision {
    CommitNew(Vec<ValidatedArtifact>),
    IdempotentReplay,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StopDecision {
    Record,
    Idempotent,
}

fn verify(
    job: &Job,
    credentials: &LeaseCredentials,
    current_incarnation: &str,
) -> Result<(), FenceError> {
    if credentials.incarnation != current_incarnation {
        return Err(FenceError::StaleWorker);
    }
    if !job.lease.as_ref().is_some_and(|lease| {
        lease.worker_id == credentials.worker_id
            && lease.incarnation == credentials.incarnation
            && lease.token == credentials.token
    }) {
        return Err(FenceError::StaleLease);
    }
    Ok(())
}

/// Authorize a completion without changing state or writing artifacts.
pub fn decide_complete(
    job: &Job,
    credentials: &LeaseCredentials,
    current_incarnation: &str,
    now: DateTime<Utc>,
    result: &JobResult,
) -> Result<CompletionDecision, FenceError> {
    verify(job, credentials, current_incarnation)?;
    if let Some(previous) = &job.result {
        return if previous == result {
            Ok(CompletionDecision::IdempotentReplay)
        } else {
            Err(FenceError::ConflictingResult)
        };
    }
    if job.status != JobStatus::Leased
        || job
            .lease
            .as_ref()
            .is_none_or(|lease| now >= lease.expires_at)
    {
        return Err(FenceError::StaleLease);
    }
    let artifacts = validate_artifacts(&job.request, result).map_err(|_| FenceError::InvalidJob)?;
    Ok(CompletionDecision::CommitNew(artifacts))
}

/// Authorize a cancellation acknowledgement, including after lease expiry.
pub fn decide_acknowledge_stopped(
    job: &Job,
    credentials: &LeaseCredentials,
    current_incarnation: &str,
) -> Result<StopDecision, FenceError> {
    verify(job, credentials, current_incarnation)?;
    if job.archived || job.status != JobStatus::Cancelled {
        return Err(FenceError::StaleLease);
    }
    Ok(if job.stopped_at.is_some() {
        StopDecision::Idempotent
    } else {
        StopDecision::Record
    })
}

/// Cancel only live jobs, preserving the claim on a leased cancellation.
pub fn cancel(job: &mut Job) {
    match job.status {
        JobStatus::Queued => {
            job.status = JobStatus::Cancelled;
            job.lease = None;
        }
        JobStatus::Leased => job.status = JobStatus::Cancelled,
        _ => {}
    }
}
/// Mark an expired live lease lost; terminal jobs remain unchanged.
pub fn expire(job: &mut Job, now: DateTime<Utc>) {
    if job.status == JobStatus::Leased
        && job
            .lease
            .as_ref()
            .is_some_and(|lease| now >= lease.expires_at)
    {
        job.status = JobStatus::Lost;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{JobOutcome, JobRequest, Lease};
    use chrono::Duration;
    use serde_json::json;

    fn fixture() -> (Job, LeaseCredentials, DateTime<Utc>, JobResult) {
        let now = Utc::now();
        let credentials = LeaseCredentials {
            worker_id: "worker".into(),
            incarnation: "inc".into(),
            token: "token".into(),
        };
        let job = Job {
            id: "session/execution".into(),
            status: JobStatus::Leased,
            request: JobRequest::Raw(json!({})),
            lease: Some(Lease {
                worker_id: credentials.worker_id.clone(),
                incarnation: credentials.incarnation.clone(),
                token: credentials.token.clone(),
                expires_at: now + Duration::seconds(1),
            }),
            result: None,
            stopped_at: None,
            events: vec![],
            event_count: 0,
            archived: false,
        };
        let result = JobResult {
            outcome: JobOutcome::Succeeded,
            output: json!({}),
            artifacts: vec![],
            error: None,
        };
        (job, credentials, now, result)
    }
    #[test]
    fn replay_and_expiry_obey_fence_order() {
        let (mut job, credentials, now, result) = fixture();
        assert!(matches!(
            decide_complete(&job, &credentials, "inc", now, &result),
            Ok(CompletionDecision::CommitNew(_))
        ));
        job.result = Some(result.clone());
        job.status = JobStatus::Succeeded;
        job.archived = true;
        assert_eq!(
            decide_complete(
                &job,
                &credentials,
                "inc",
                now + Duration::seconds(10),
                &result
            ),
            Ok(CompletionDecision::IdempotentReplay)
        );
        let mut changed = result.clone();
        changed.output = json!(1);
        assert_eq!(
            decide_complete(&job, &credentials, "inc", now, &changed),
            Err(FenceError::ConflictingResult)
        );
        assert_eq!(
            decide_complete(&job, &credentials, "other", now, &result),
            Err(FenceError::StaleWorker)
        );
        let mut stale = credentials.clone();
        stale.token = "wrong".into();
        assert_eq!(
            decide_complete(&job, &stale, "inc", now, &result),
            Err(FenceError::StaleLease)
        );
        cancel(&mut job);
        expire(&mut job, now + Duration::seconds(10));
        assert_eq!(job.status, JobStatus::Succeeded);
    }
    #[test]
    fn cancelled_claim_acknowledges_without_expiry_check() {
        let (mut job, credentials, now, _) = fixture();
        cancel(&mut job);
        expire(&mut job, now + Duration::seconds(10));
        assert_eq!(
            decide_acknowledge_stopped(&job, &credentials, "inc"),
            Ok(StopDecision::Record)
        );
        job.stopped_at = Some(now);
        assert_eq!(
            decide_acknowledge_stopped(&job, &credentials, "inc"),
            Ok(StopDecision::Idempotent)
        );
        job.archived = true;
        assert_eq!(
            decide_acknowledge_stopped(&job, &credentials, "inc"),
            Err(FenceError::StaleLease)
        );
    }
}
