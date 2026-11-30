//! Execute each required following-timeline request under the original deadline.

use http::{HeaderValue, StatusCode};
use noko_plugin_x_core::memory::UserMemory;
use serde_json::Value;
use tokio::time::{Instant, timeout_at};
use tokio_util::sync::CancellationToken;

use crate::{
    following_timeline::{FollowingTimelineRequest, TimelineBuffer, authenticated_id},
    post_details::PostFields,
    recent_search::RecentSearchPage,
    sdk_reader::{FollowingTimelinePlan, WorkflowPolicy},
};

use super::{
    ProviderProblem, ProviderResult, ReadAttempt, ReadExecutor, ReadOutcome, ReadPage,
    RecentSearchError, ResourceKind, UserMemoryReport, author_memory::hydrate_primary_authors,
};

struct TimelineRead<'a> {
    executor: &'a ReadExecutor,
    authorization: HeaderValue,
    policy: WorkflowPolicy,
    cancel: &'a CancellationToken,
    deadline: Instant,
    attempt: &'a mut ReadAttempt,
}

impl TimelineRead<'_> {
    async fn get(
        &mut self,
        target: String,
        kind: ResourceKind,
    ) -> Result<ProviderResult<Value>, RecentSearchError> {
        let mut step = self.attempt.required_step();
        let mut policy = self.policy;
        policy.timeout = self.deadline.saturating_duration_since(Instant::now());
        let result = timeout_at(
            self.deadline,
            self.executor.execute_request(
                target,
                policy,
                self.authorization.clone(),
                self.cancel,
                &mut step,
                kind,
            ),
        )
        .await
        .unwrap_or(Err(RecentSearchError::TimedOut));
        self.attempt.append_required_step(step);
        result
    }
}

impl ReadExecutor {
    pub(super) async fn execute_following_timeline(
        &self,
        plan: &FollowingTimelinePlan,
        authorization: HeaderValue,
        cancel: &CancellationToken,
        attempt: &mut ReadAttempt,
        memory: Option<&UserMemory>,
    ) -> Result<(ReadOutcome, Option<UserMemoryReport>), RecentSearchError> {
        // Reject manual plans that bypass the zero-retry workflow parser.
        if plan.policy.retries != 0 {
            return Err(RecentSearchError::InvalidRequest);
        }
        let deadline = Instant::now()
            .checked_add(plan.policy.timeout)
            .ok_or(RecentSearchError::InvalidRequest)?;
        let mut reader = TimelineRead {
            executor: self,
            authorization,
            policy: plan.policy,
            cancel,
            deadline,
            attempt,
        };
        let account = reader
            .get(
                FollowingTimelineRequest::account_target(),
                ResourceKind::User,
            )
            .await?
            .project(authenticated_id)?;
        let account = match account {
            ProviderResult::Page(id) => id,
            ProviderResult::Failure(status, problem) => {
                return Ok((failure(status, problem), None));
            }
        };
        let users = reader
            .get(plan.request.following_target(&account), ResourceKind::User)
            .await?
            .project(|payload| plan.request.users_from_payload(payload))?;
        let users = match users {
            ProviderResult::Page(users) => users,
            ProviderResult::Failure(status, problem) => {
                return Ok((failure(status, problem), None));
            }
        };

        let mut timeline = TimelineBuffer::default();
        for user in users {
            match reader
                .get(plan.request.tweets_target(&user), ResourceKind::Post)
                .await?
            {
                ProviderResult::Page(payload) => timeline
                    .append(&plan.request, payload)
                    .map_err(RecentSearchError::InvalidPayload)?,
                ProviderResult::Failure(status, problem) => {
                    return Ok((failure(status, problem), None));
                }
            }
        }

        let mut raw = timeline.into_payload(&plan.request);
        let fields = PostFields {
            text: true,
            ..plan.request.fields
        };
        let mut memory_report = memory
            .filter(|_| fields.author)
            .map(|memory| hydrate_primary_authors(&mut raw, memory));
        let page = RecentSearchPage::from_provider_payload_with_fields(raw, fields)
            .map_err(RecentSearchError::InvalidPayload)?;
        if let Some(report) = &mut memory_report {
            report.retain_projected_authors(&page.posts);
        }
        if cancel.is_cancelled() {
            return Err(RecentSearchError::Cancelled);
        }
        if Instant::now() >= deadline {
            return Err(RecentSearchError::TimedOut);
        }
        Ok((
            ReadOutcome::Page(ReadPage::FollowingTimeline(page)),
            memory_report,
        ))
    }
}

fn failure(status: StatusCode, problem: Option<ProviderProblem>) -> ReadOutcome {
    match problem {
        Some(problem) => ReadOutcome::ProviderFailureWithProblem(status, problem),
        None => ReadOutcome::ProviderFailure(status),
    }
}
