//! Optional response-local hydration using caller-owned X author memory.

use std::collections::{BTreeMap, BTreeSet};

use http::HeaderValue;
use noko_plugin_x_core::{
    auth::encode_request_query,
    memory::{UserMemory, UserMetadata},
};
use serde_json::{Map, Value, json};
use tokio::time::Instant;

use super::{
    CancellationToken, PostLookupPage, ProviderFailure, ProviderResult, ReadAttempt, ReadExecutor,
    ReadOutcome, ReadPage, ReadPlan, ReadReport, ResourceKind, Secret, WorkflowPolicy,
    bearer_authorization,
};

const USER_LOOKUP_BATCH: usize = 100;

/// Newly learned author metadata and the number of valid IDs left unresolved.
#[derive(Debug, Default)]
pub struct UserMemoryReport {
    /// Validated rows learned during this read, ordered by provider ID.
    pub delta: Vec<UserMetadata>,
    /// Number of unique, valid author IDs whose metadata remains unavailable.
    pub unavailable_count: usize,
}

impl ReadExecutor {
    /// Send a typed X read using the caller's author metadata and a shared deadline.
    ///
    /// Failed optional user lookups leave otherwise valid posts available.
    pub async fn execute_read_bearer_with_user_memory(
        &self,
        plan: &ReadPlan,
        token: &Secret,
        cancel: &CancellationToken,
        memory: &mut UserMemory,
    ) -> ReadReport {
        let mut attempt = ReadAttempt::observed();
        let mut user_memory = UserMemoryReport::default();
        let result = match (bearer_authorization(token), plan) {
            (Err(error), _) => Err(error),
            (Ok(authorization), ReadPlan::FollowingTimeline(plan)) => self
                .execute_following_timeline(plan, authorization, cancel, &mut attempt, Some(memory))
                .await
                .map(|(outcome, report)| {
                    user_memory = report.unwrap_or_default();
                    outcome
                }),
            (Ok(authorization), _) => {
                let mut primary = plan.clone();
                let (target, policy, author, lookup, primary_only) = match &mut primary {
                    ReadPlan::AccountMe(_) | ReadPlan::FollowingTimeline(_) => {
                        return self
                            .execute_read_bearer_with_diagnostics(plan, token, cancel)
                            .await;
                    }
                    ReadPlan::RecentSearch(plan) => {
                        let primary_only = plan.request.is_collection();
                        plan.request.fields.omit_author_expansion = !primary_only;
                        (
                            plan.request.request_target(),
                            plan.policy,
                            plan.request.fields.author,
                            None,
                            primary_only,
                        )
                    }
                    ReadPlan::PostLookup(plan) => {
                        let primary_only = plan.request.is_collection();
                        plan.request.fields.omit_author_expansion = !primary_only;
                        (
                            plan.request.request_target(),
                            plan.policy,
                            plan.request.fields.author,
                            Some(&plan.request),
                            primary_only,
                        )
                    }
                };
                let started = Instant::now();
                match self
                    .execute_request(
                        target,
                        policy,
                        authorization.clone(),
                        cancel,
                        &mut attempt,
                        ResourceKind::Post,
                    )
                    .await
                {
                    Ok(ProviderResult::Page(mut raw)) => {
                        if author && valid_primary_shape(&raw, lookup) {
                            user_memory = if primary_only {
                                hydrate_primary_authors(&mut raw, memory)
                            } else {
                                AuthorLookup {
                                    executor: self,
                                    authorization: &authorization,
                                    cancel,
                                    started,
                                    policy,
                                }
                                .hydrate(&mut raw, memory, &mut attempt)
                                .await
                            };
                        }
                        let page = match &primary {
                            ReadPlan::RecentSearch(plan) => plan
                                .request
                                .project_payload(raw)
                                .map(ReadPage::RecentSearch),
                            ReadPlan::PostLookup(plan) => {
                                PostLookupPage::from_provider_payload(raw, &plan.request)
                                    .map(ReadPage::PostLookup)
                            }
                            ReadPlan::AccountMe(_) | ReadPlan::FollowingTimeline(_) => {
                                unreachable!("this operation does not use author memory")
                            }
                        };
                        page.map(ReadOutcome::Page)
                            .map_err(super::RecentSearchError::InvalidPayload)
                    }
                    Ok(ProviderResult::Failure(status, None)) => {
                        Ok(ReadOutcome::ProviderFailure(status))
                    }
                    Ok(ProviderResult::Failure(status, Some(problem))) => {
                        Ok(ReadOutcome::ProviderFailureWithProblem(status, problem))
                    }
                    Err(error) => Err(error),
                }
            }
        };
        let mut report = attempt.report(result);
        if matches!(report.result, Ok(ReadOutcome::Page(_))) {
            user_memory
                .delta
                .retain(|user| memory.remember(user.clone()));
            report.user_memory = Some(user_memory);
        }
        report
    }
}

struct AuthorLookup<'a> {
    executor: &'a ReadExecutor,
    authorization: &'a HeaderValue,
    cancel: &'a CancellationToken,
    started: Instant,
    policy: WorkflowPolicy,
}

impl AuthorLookup<'_> {
    async fn hydrate(
        &self,
        raw: &mut Value,
        memory: &UserMemory,
        primary_attempt: &mut ReadAttempt,
    ) -> UserMemoryReport {
        let mut authors = ResponseAuthors::new(raw);
        let missing: Vec<_> = authors
            .ids
            .iter()
            .filter(|id| !authors.supplied.contains_key(*id) && memory.get(id).is_none())
            .take(memory.lookup_capacity())
            .cloned()
            .collect();
        let mut delta = Vec::new();
        for batch in missing.chunks(USER_LOOKUP_BATCH) {
            let remaining = self.policy.timeout.saturating_sub(self.started.elapsed());
            if remaining.is_zero() || self.cancel.is_cancelled() {
                break;
            }
            let ids = batch.join(",");
            let query = encode_request_query(&[("ids", &ids), ("user.fields", "id,name,username")]);
            let mut attempt = ReadAttempt::observed();
            let result = self
                .executor
                .execute_request(
                    format!("/2/users?{query}"),
                    WorkflowPolicy {
                        timeout: remaining,
                        provider_failure: ProviderFailure::Fail,
                        ..self.policy
                    },
                    self.authorization.clone(),
                    self.cancel,
                    &mut attempt,
                    ResourceKind::User,
                )
                .await;
            primary_attempt.append_observations(attempt);
            if let Ok(ProviderResult::Page(response)) = result {
                let resolved: BTreeMap<_, _> = rows(response.get("data"))
                    .iter()
                    .filter_map(provider_user)
                    .filter(|user| {
                        batch
                            .binary_search_by(|id| id.as_str().cmp(user.id()))
                            .is_ok()
                    })
                    .map(|user| (user.id().to_owned(), user))
                    .collect();
                for user in resolved.into_values() {
                    authors.supplied.insert(user.id().to_owned(), user.clone());
                    delta.push(user);
                }
            }
        }
        authors.hydrate(raw, memory, delta)
    }
}

struct ResponseAuthors {
    ids: BTreeSet<String>,
    supplied: BTreeMap<String, UserMetadata>,
}

impl ResponseAuthors {
    fn new(raw: &Value) -> Self {
        let ids: BTreeSet<String> = rows(raw.get("data"))
            .iter()
            .chain(rows(raw.pointer("/includes/tweets")))
            .filter_map(|post| post.get("author_id").and_then(Value::as_str))
            .filter(|id| {
                (1..=32).contains(&id.len()) && id.bytes().all(|byte| byte.is_ascii_digit())
            })
            .map(str::to_owned)
            .collect();
        let supplied: BTreeMap<_, _> = rows(raw.pointer("/includes/users"))
            .iter()
            .filter_map(provider_user)
            .filter(|user| ids.contains(user.id()))
            .map(|user| (user.id().to_owned(), user))
            .collect();
        Self { ids, supplied }
    }

    fn hydrate(
        mut self,
        raw: &mut Value,
        memory: &UserMemory,
        delta: Vec<UserMetadata>,
    ) -> UserMemoryReport {
        for id in &self.ids {
            if let Some(user) = memory.get(id) {
                self.supplied
                    .entry(id.clone())
                    .or_insert_with(|| user.clone());
            }
        }
        let root = raw.as_object_mut().expect("checked primary object");
        let includes = root
            .entry("includes")
            .or_insert_with(|| Value::Object(Map::new()));
        if !includes.is_object() {
            *includes = Value::Object(Map::new());
        }
        includes["users"] = Value::Array(self.supplied.values().map(|user| json!(user)).collect());
        UserMemoryReport {
            delta,
            unavailable_count: self.ids.len() - self.supplied.len(),
        }
    }
}

pub(super) fn hydrate_primary_authors(raw: &mut Value, memory: &UserMemory) -> UserMemoryReport {
    let authors = ResponseAuthors::new(raw);
    let delta = authors
        .supplied
        .values()
        .filter(|user| memory.get(user.id()).is_none())
        .cloned()
        .collect();
    authors.hydrate(raw, memory, delta)
}

impl UserMemoryReport {
    pub(super) fn retain_projected_authors(&mut self, posts: &[Value]) {
        fn gather<'a>(post: &'a Value, ids: &mut BTreeSet<&'a str>) {
            if let Some(id) = post.pointer("/author/id").and_then(Value::as_str) {
                ids.insert(id);
            }
            for referenced in rows(post.get("referencedPosts")) {
                gather(referenced, ids);
            }
            for relation in ["quote", "replyTo", "repost"] {
                if let Some(referenced) = post.get(relation).filter(|post| post.is_object()) {
                    gather(referenced, ids);
                }
            }
        }
        if !self.delta.is_empty() {
            let mut ids = BTreeSet::new();
            for post in posts {
                gather(post, &mut ids);
            }
            self.delta.retain(|user| ids.contains(user.id()));
        }
    }
}

fn rows(value: Option<&Value>) -> &[Value] {
    value.and_then(Value::as_array).map_or(&[], Vec::as_slice)
}

fn provider_user(row: &Value) -> Option<UserMetadata> {
    let id = row.get("id")?.as_str()?;
    let username = row.get("username")?.as_str()?;
    let name = row.get("name").and_then(Value::as_str).map(str::to_owned);
    UserMetadata::new(id.to_owned(), username.to_owned(), name).ok()
}

#[cfg(test)]
#[path = "author_memory_tests.rs"]
mod tests;

fn valid_primary_shape(
    payload: &Value,
    lookup: Option<&crate::post_lookup::PostLookupRequest>,
) -> bool {
    let Some(object) = payload.as_object() else {
        return false;
    };
    match object.get("data") {
        None | Some(Value::Null)
            if lookup.is_none_or(|request| request.allows_absent_data(object)) => {}
        Some(Value::Array(rows)) if lookup.is_some() => {
            if !lookup.is_some_and(|request| request.accepts_collection_roots(rows))
                || rows
                    .iter()
                    .any(|row| !row.get("id").is_some_and(Value::is_string))
            {
                return false;
            }
        }
        Some(Value::Array(rows)) if rows.iter().all(Value::is_object) => {}
        _ => return false,
    }
    lookup.is_some()
        || object
            .get("meta")
            .is_none_or(|meta| meta.is_null() || meta.is_object())
}
