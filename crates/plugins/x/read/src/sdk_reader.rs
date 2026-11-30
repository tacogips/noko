//! Validation and request policy for read-only workflow invocations.

use std::time::Duration;

use noko_tool_kit::{
    catalog::OperationKind,
    graphql::{ast::GqlValue, parser},
};
use serde_json::{Map, Value};

use crate::{
    following_timeline::FollowingTimelineRequest, graphql_read::Projection,
    post_lookup::PostLookupRequest, recent_search::RecentSearchRequest,
};

mod graphql;
mod selection;

/// Provider failures either fail the step or become structured output.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProviderFailure {
    /// Fail the workflow step.
    Fail,
    /// Return the provider failure as output.
    Output,
}

/// Validated workflow request policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WorkflowPolicy {
    /// Adapter-level retry count; the workflow owns retries.
    pub retries: u32,
    /// Timeout capped to the remaining step deadline.
    pub timeout: Duration,
    /// Handling of provider failures.
    pub provider_failure: ProviderFailure,
}

/// Validated recent-search parameters and the SDK reader's request policy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecentSearchPlan {
    /// Request parameters before any provider transport is selected.
    pub request: RecentSearchRequest,
    /// Retry, timeout, and failure policy inherited from the SDK reader.
    pub policy: WorkflowPolicy,
}

pub(crate) fn search_projection(
    selection: &Map<String, Value>,
) -> Result<Projection, &'static str> {
    selection::parse(&serde_json::json!({"select": selection}), "searchPosts")?
        .ok_or("search selection is required")
}

/// Plan a structured or literal GraphQL `searchPosts` request without invoking a provider.
///
/// Returns `None` for operations outside this planner's supported surface.
pub fn plan_recent_search(
    config: &Value,
    timeout: Duration,
    remaining: Duration,
) -> Result<Option<RecentSearchPlan>, &'static str> {
    Ok(prepare_recent_search(config, timeout, remaining)?.map(|(plan, _)| plan))
}

fn prepare_recent_search(
    config: &Value,
    timeout: Duration,
    remaining: Duration,
) -> Result<Option<(RecentSearchPlan, Option<Projection>)>, &'static str> {
    let policy = validate(config, timeout, remaining)?;
    let (request, projection) = match config.get("operation").and_then(Value::as_str) {
        Some("searchPosts") => {
            let arguments = config
                .get("arguments")
                .and_then(Value::as_object)
                .ok_or("searchPosts arguments must be an object")?;
            let mut request = RecentSearchRequest::from_arguments(arguments)?;
            let projection = selection::parse(config, "searchPosts")?;
            if let Some(projection) = &projection {
                request.fields = projection.post_fields();
            }
            (request, projection)
        }
        Some(_) => return Ok(None),
        None => {
            let document = config
                .get("queryTemplate")
                .and_then(Value::as_str)
                .ok_or("queryTemplate is required")?;
            let Some(arguments) = graphql::search_arguments(document)? else {
                return Ok(None);
            };
            let mut request = RecentSearchRequest::from_arguments(&arguments)?;
            if let Ok(document) = parser::parse(document)
                && let [root] = document.fields.as_slice()
            {
                request.fields = crate::graphql_read::requested_post_fields(&root.selection);
            }
            (request, None)
        }
    };
    Ok(Some((RecentSearchPlan { request, policy }, projection)))
}

/// A validated exact-ID lookup and its SDK request policy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PostLookupPlan {
    /// Deduplicated exact post IDs.
    pub request: PostLookupRequest,
    /// Retry, timeout, and provider failure behavior.
    pub policy: WorkflowPolicy,
}

/// Read the account associated with the caller's user-context credential.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountMePlan {
    /// Deadline, retries, and provider failure behavior inherited from the caller.
    pub policy: WorkflowPolicy,
}

/// Validated limits and workflow policy for a bounded following timeline.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FollowingTimelinePlan {
    /// Provider limits and requested post fields.
    pub request: FollowingTimelineRequest,
    /// One shared deadline and workflow-owned retry and failure policy.
    pub policy: WorkflowPolicy,
}

/// The typed operations available through the bounded read executor.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ReadPlan {
    /// Search one page of recent posts.
    RecentSearch(RecentSearchPlan),
    /// Look up one batch of exact post IDs.
    PostLookup(PostLookupPlan),
    /// Read the authenticated user's profile.
    AccountMe(AccountMePlan),
    /// Read a bounded page aggregated from accounts followed by the caller.
    FollowingTimeline(FollowingTimelinePlan),
}

/// A validated typed SDK request and its optional output selection.
pub struct PlannedRead {
    /// The provider request and workflow-owned transport policy.
    pub plan: ReadPlan,
    /// Shared GraphQL projection for a structured selection or literal query.
    pub projection: Option<Projection>,
}

/// Plan the supported SDK read configured by `operation` or `queryTemplate`.
///
/// Explicit structured selections and literal queries produce a projection to
/// apply to the resulting `ReadPage`. Structured configurations with no
/// selection keep the typed page.
pub fn plan_read(
    config: &Value,
    timeout: Duration,
    remaining: Duration,
) -> Result<Option<PlannedRead>, &'static str> {
    let mut planned =
        if let Some((plan, projection)) = prepare_recent_search(config, timeout, remaining)? {
            Some(PlannedRead {
                plan: ReadPlan::RecentSearch(plan),
                projection,
            })
        } else {
            prepare_post_lookup(config, timeout, remaining)?.map(|(plan, projection)| PlannedRead {
                plan: ReadPlan::PostLookup(plan),
                projection,
            })
        };
    let Some(selected) = planned.as_mut() else {
        if let Some(account) = prepare_account_me(config, timeout, remaining)? {
            return Ok(Some(account));
        }
        return prepare_following_timeline(config, timeout, remaining);
    };
    if let Some(template) = config.get("queryTemplate").and_then(Value::as_str) {
        let timeout = match &selected.plan {
            ReadPlan::RecentSearch(plan) => plan.policy.timeout,
            ReadPlan::PostLookup(plan) => plan.policy.timeout,
            ReadPlan::AccountMe(plan) => plan.policy.timeout,
            ReadPlan::FollowingTimeline(plan) => plan.policy.timeout,
        };
        let (_, projection) =
            Projection::plan(template, timeout).map_err(|_| "invalid X read queryTemplate")?;
        selected.projection = Some(projection);
    }
    Ok(planned)
}

fn prepare_account_me(
    config: &Value,
    timeout: Duration,
    remaining: Duration,
) -> Result<Option<PlannedRead>, &'static str> {
    let policy = validate(config, timeout, remaining)?;
    let projection = match config.get("operation").and_then(Value::as_str) {
        Some("accountMe") => {
            if config
                .get("arguments")
                .is_some_and(|value| !value.as_object().is_some_and(Map::is_empty))
            {
                return Err("accountMe does not accept arguments");
            }
            selection::parse(config, "accountMe")?
        }
        Some(_) => return Ok(None),
        None => {
            let template = config
                .get("queryTemplate")
                .and_then(Value::as_str)
                .ok_or("queryTemplate is required")?;
            let document = parser::parse(template).map_err(|_| "invalid GraphQL queryTemplate")?;
            if !matches!(document.fields.as_slice(), [root] if root.name == "accountMe") {
                return Ok(None);
            }
            let (_, projection) = Projection::plan(template, policy.timeout)
                .map_err(|_| "invalid accountMe queryTemplate")?;
            Some(projection)
        }
    };
    Ok(Some(PlannedRead {
        plan: ReadPlan::AccountMe(AccountMePlan { policy }),
        projection,
    }))
}

fn prepare_following_timeline(
    config: &Value,
    timeout: Duration,
    remaining: Duration,
) -> Result<Option<PlannedRead>, &'static str> {
    let policy = validate(config, timeout, remaining)?;
    let (plan, projection) = match config.get("operation").and_then(Value::as_str) {
        Some("followingTimeline") => {
            let defaults = Map::new();
            let arguments = config.get("arguments").map_or(Ok(&defaults), |arguments| {
                arguments
                    .as_object()
                    .ok_or("followingTimeline arguments must be an object")
            })?;
            let mut request = FollowingTimelineRequest::from_arguments(arguments)?;
            let projection = selection::parse(config, "followingTimeline")?;
            if let Some(projection) = &projection {
                request.fields = projection.post_fields();
            }
            (FollowingTimelinePlan { request, policy }, projection)
        }
        Some(_) => return Ok(None),
        None => {
            let template = config
                .get("queryTemplate")
                .and_then(Value::as_str)
                .ok_or("queryTemplate is required")?;
            let document = parser::parse(template).map_err(|_| "invalid GraphQL queryTemplate")?;
            let [root] = document.fields.as_slice() else {
                return Ok(None);
            };
            if root.name != "followingTimeline" {
                return Ok(None);
            }
            if document.kind != OperationKind::Query || !document.variables.is_empty() {
                return Err("followingTimeline requires a literal query");
            }
            let [root] = document
                .fields
                .try_into()
                .map_err(|_| "followingTimeline requires one root field")?;
            let (plan, projection) = Projection::plan_following_timeline(root, policy)
                .map_err(|_| "invalid followingTimeline queryTemplate")?;
            (plan, Some(projection))
        }
    };
    Ok(Some(PlannedRead {
        plan: ReadPlan::FollowingTimeline(plan),
        projection,
    }))
}

/// Plan a structured or single literal GraphQL exact-ID `posts` request.
pub fn plan_post_lookup(
    config: &Value,
    timeout: Duration,
    remaining: Duration,
) -> Result<Option<PostLookupPlan>, &'static str> {
    Ok(prepare_post_lookup(config, timeout, remaining)?.map(|(plan, _)| plan))
}

fn prepare_post_lookup(
    config: &Value,
    timeout: Duration,
    remaining: Duration,
) -> Result<Option<(PostLookupPlan, Option<Projection>)>, &'static str> {
    let policy = validate(config, timeout, remaining)?;
    let (request, projection) = match config.get("operation").and_then(Value::as_str) {
        Some("posts") => {
            let arguments = config
                .get("arguments")
                .and_then(Value::as_object)
                .ok_or("posts arguments must be an object")?;
            let mut request = PostLookupRequest::from_arguments(arguments)?;
            let projection = selection::parse(config, "posts")?;
            if let Some(projection) = &projection {
                request.fields = projection.post_fields();
            }
            (request, projection)
        }
        Some(_) => return Ok(None),
        None => {
            let source = config
                .get("queryTemplate")
                .and_then(Value::as_str)
                .ok_or("queryTemplate is required")?;
            let document = parser::parse(source).map_err(|_| "invalid GraphQL queryTemplate")?;
            if document.kind != OperationKind::Query || !document.variables.is_empty() {
                return Ok(None);
            }
            let [root] = document.fields.as_slice() else {
                return Ok(None);
            };
            if root.name != "posts" {
                return Ok(None);
            }
            crate::graphql_read::validate_lookup_selection(&root.selection)
                .map_err(|_| "unsupported posts selection")?;
            let arguments = post_lookup_arguments(&root.arguments)?;
            let mut request = PostLookupRequest::from_arguments(&arguments)?;
            request.fields = crate::graphql_read::requested_post_fields(&root.selection);
            (request, None)
        }
    };
    Ok(Some((PostLookupPlan { request, policy }, projection)))
}

/// Convert the supported literal exact-ID arguments to the structured SDK form.
pub(crate) fn post_lookup_arguments(
    args: &[(String, GqlValue)],
) -> Result<Map<String, Value>, &'static str> {
    let [(name, GqlValue::List(ids))] = args else {
        return Err("posts requires one ids list argument");
    };
    if name != "ids" {
        return Err("unsupported posts argument");
    }
    let ids = ids
        .iter()
        .map(|id| match id {
            GqlValue::String(id) => Ok(Value::String(id.clone())),
            GqlValue::Number(id) => Ok(Value::Number(id.clone())),
            _ => Err("posts.ids must contain literal post IDs"),
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(Map::from_iter([(name.clone(), Value::Array(ids))]))
}

/// Validate the legacy or canonical reader form and derive its request policy.
pub fn validate(
    config: &Value,
    timeout: Duration,
    remaining: Duration,
) -> Result<WorkflowPolicy, &'static str> {
    let object = config.as_object().ok_or("config must be an object")?;
    let operation = object.get("operation");
    let template = object.get("queryTemplate");
    if operation.is_some() && template.is_some() {
        return Err("operation and queryTemplate are mutually exclusive");
    }
    match (operation, template) {
        (Some(Value::String(s)), None) if !s.trim().is_empty() => {
            if !selection::valid_name(s) {
                return Err("operation must be a literal field name");
            }
            if object.contains_key("select") && object.contains_key("selection") {
                return Err("select and selection are mutually exclusive");
            }
            if object.contains_key("variablesTemplate") || object.contains_key("nowVariables") {
                return Err("operation cannot be combined with query templates");
            }
        }
        (None, Some(Value::String(s))) if !s.trim().is_empty() => {
            if ["arguments", "selection", "select"]
                .iter()
                .any(|key| object.contains_key(*key))
            {
                return Err("queryTemplate cannot be combined with arguments or selection");
            }
        }
        _ => return Err("operation or queryTemplate is required"),
    }
    let provider_failure = match object.get("providerFailure") {
        None => ProviderFailure::Fail,
        Some(Value::String(value)) if value == "fail" => ProviderFailure::Fail,
        Some(Value::String(value)) if value == "output" => ProviderFailure::Output,
        _ => return Err("invalid providerFailure"),
    };
    let timeout = timeout.min(remaining);
    if timeout.is_zero() {
        return Err("workflow deadline elapsed");
    }
    Ok(WorkflowPolicy {
        retries: 0,
        timeout,
        provider_failure,
    })
}

#[cfg(test)]
mod tests {
    use super::{ProviderFailure, validate};
    use serde_json::json;
    use std::time::Duration;

    #[test]
    fn template_output_pins_retries_and_deadline() {
        let policy = validate(
            &json!({"queryTemplate":"query { me }", "providerFailure":"output"}),
            Duration::from_secs(30),
            Duration::from_secs(2),
        )
        .unwrap();
        assert_eq!(policy.retries, 0);
        assert_eq!(policy.timeout, Duration::from_secs(2));
        assert_eq!(policy.provider_failure, ProviderFailure::Output);
    }

    #[test]
    fn template_conflicts_are_rejected() {
        for config in [
            json!({"queryTemplate":"q", "arguments":{}}),
            json!({"queryTemplate":"q", "operation":"me"}),
        ] {
            assert!(validate(&config, Duration::from_secs(1), Duration::from_secs(1)).is_err());
        }
    }
}
