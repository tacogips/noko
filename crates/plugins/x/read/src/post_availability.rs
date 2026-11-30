//! Response-local availability of posts requested by exact ID.

use serde::Serialize;
use serde_json::Value;
use std::collections::{HashMap, HashSet};

const MAX_LOOKUP_ERRORS: usize = 1_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
enum Status {
    Available,
    Unavailable,
    Unknown,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
enum Reason {
    Returned,
    Filtered,
    Missing,
    Unknown,
    NotFound,
    Forbidden,
}

impl Reason {
    fn status(self) -> Status {
        match self {
            Self::Returned => Status::Available,
            Self::NotFound | Self::Forbidden => Status::Unavailable,
            Self::Filtered | Self::Missing | Self::Unknown => Status::Unknown,
        }
    }
}

/// The availability observed in one response. Future access can differ.
#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PostAvailability {
    post_id: String,
    status: Status,
    reason: Reason,
}

/// Classify exact requested IDs in first-request order, using the projected posts
/// and the provider diagnostics as distinct sources of evidence.
pub fn lookup_availability(
    provider: &Value,
    posts: &[Value],
    requested_ids: &[String],
) -> Vec<PostAvailability> {
    let projected_ids = post_ids(posts);
    let provider_posts = provider["data"].as_array().map_or(&[][..], Vec::as_slice);
    let provider_ids = post_ids(provider_posts);
    let diagnostics = diagnostics(provider);
    let mut seen = HashSet::new();

    requested_ids
        .iter()
        .filter_map(|post_id| {
            let id = post_id.as_str();
            if !seen.insert(id) {
                return None;
            }
            let reason = if projected_ids.contains(id) {
                Reason::Returned
            } else if provider_ids.contains(id) {
                Reason::Filtered
            } else if let Some(diagnostics) = &diagnostics {
                diagnostics.get(id).copied().unwrap_or(Reason::Missing)
            } else {
                Reason::Unknown
            };
            Some(PostAvailability {
                post_id: post_id.clone(),
                status: reason.status(),
                reason,
            })
        })
        .collect()
}

fn post_ids(posts: &[Value]) -> HashSet<&str> {
    posts
        .iter()
        .filter_map(|post| post["id"].as_str())
        .collect()
}

fn diagnostics(provider: &Value) -> Option<HashMap<&str, Reason>> {
    classify_errors(provider.get("errors"))
}

pub(crate) fn has_exact_absence(errors: Option<&Value>, requested_ids: &[String]) -> bool {
    classify_errors(errors).is_some_and(|bound| {
        requested_ids.iter().any(|id| {
            matches!(
                bound.get(id.as_str()),
                Some(Reason::NotFound | Reason::Forbidden)
            )
        })
    })
}

fn classify_errors(errors: Option<&Value>) -> Option<HashMap<&str, Reason>> {
    let mut bound = HashMap::new();
    let Some(errors) = errors.and_then(Value::as_array) else {
        return Some(bound);
    };
    if errors.len() > MAX_LOOKUP_ERRORS {
        return None;
    }
    for error in errors {
        let Some(post_id) = bound_tweet_id(error) else {
            continue;
        };
        let reason = match error["type"].as_str() {
            Some(
                "https://api.x.com/2/problems/resource-not-found"
                | "https://api.twitter.com/2/problems/resource-not-found",
            ) => Reason::NotFound,
            Some(
                "https://api.x.com/2/problems/not-authorized-for-resource"
                | "https://api.twitter.com/2/problems/not-authorized-for-resource",
            ) => Reason::Forbidden,
            _ => Reason::Unknown,
        };
        bound
            .entry(post_id)
            .and_modify(|existing| {
                if *existing != reason {
                    *existing = Reason::Unknown;
                }
            })
            .or_insert(reason);
    }
    Some(bound)
}

fn bound_tweet_id(error: &Value) -> Option<&str> {
    if error["resource_type"].as_str() != Some("tweet") {
        return None;
    }
    if let Some(id) = error["resource_id"].as_str() {
        return Some(id);
    }
    if error["parameter"].as_str() == Some("ids") {
        return error["value"].as_str();
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const NOT_FOUND: &str = "https://api.x.com/2/problems/resource-not-found";
    const FORBIDDEN: &str = "https://api.twitter.com/2/problems/not-authorized-for-resource";

    fn error(id: &str, problem: &str) -> Value {
        json!({
            "resource_type": "tweet",
            "resource_id": id,
            "type": problem,
            "title": "private provider title",
            "detail": "private provider detail"
        })
    }

    fn rows(provider: &Value, posts: &[Value], requested_ids: &[&str]) -> Value {
        let ids: Vec<_> = requested_ids.iter().map(|id| (*id).to_owned()).collect();
        serde_json::to_value(lookup_availability(provider, posts, &ids)).unwrap()
    }

    #[test]
    fn preserves_first_request_order_and_keeps_only_typed_availability_fields() {
        let posts = vec![json!({"id":"1","text":"original"})];
        let provider = json!({
            "data": posts,
            "errors": [error("2", NOT_FOUND), error("3", FORBIDDEN), error("stray", NOT_FOUND)]
        });
        assert_eq!(
            rows(&provider, &posts, &["3", "1", "2", "4", "1"]),
            json!([
                {"postId":"3","status":"unavailable","reason":"forbidden"},
                {"postId":"1","status":"available","reason":"returned"},
                {"postId":"2","status":"unavailable","reason":"not-found"},
                {"postId":"4","status":"unknown","reason":"missing"}
            ])
        );
        assert_eq!(posts, vec![json!({"id":"1","text":"original"})]);
    }

    #[test]
    fn binds_only_exact_tweet_ids_and_uses_the_ids_parameter_fallback() {
        let provider = json!({
            "errors": [
                {"resource_type":"user","resource_id":"2","type":NOT_FOUND},
                {"resource_type":"tweet","parameter":"id","value":"3","type":NOT_FOUND},
                {"resource_type":"tweet","parameter":"ids","value":"4,5","type":NOT_FOUND},
                {"resource_type":"tweet","parameter":"ids","value":"6","type":NOT_FOUND},
                {"resource_type":"tweet","resource_id":"7","parameter":"ids","value":"8","type":NOT_FOUND},
                {"resource_type":"tweet","resource_id":9,"type":NOT_FOUND}
            ]
        });
        assert_eq!(
            rows(&provider, &[], &["2", "3", "4", "5", "6", "7", "8", "9"]),
            json!([
                {"postId":"2","status":"unknown","reason":"missing"},
                {"postId":"3","status":"unknown","reason":"missing"},
                {"postId":"4","status":"unknown","reason":"missing"},
                {"postId":"5","status":"unknown","reason":"missing"},
                {"postId":"6","status":"unavailable","reason":"not-found"},
                {"postId":"7","status":"unavailable","reason":"not-found"},
                {"postId":"8","status":"unknown","reason":"missing"},
                {"postId":"9","status":"unknown","reason":"missing"}
            ])
        );
    }

    #[test]
    fn conflicts_and_unrecognized_problems_do_not_prove_unavailability() {
        let provider = json!({
            "errors": [
                error("1", NOT_FOUND), error("1", FORBIDDEN), error("1", NOT_FOUND),
                error("2", "https://unrelated.example/2/problems/resource-not-found"),
                error("3", NOT_FOUND), error("3", NOT_FOUND),
                {"resource_type":"tweet","resource_id":"4"}
            ]
        });
        assert_eq!(
            rows(&provider, &[], &["1", "2", "3", "4"]),
            json!([
                {"postId":"1","status":"unknown","reason":"unknown"},
                {"postId":"2","status":"unknown","reason":"unknown"},
                {"postId":"3","status":"unavailable","reason":"not-found"},
                {"postId":"4","status":"unknown","reason":"unknown"}
            ])
        );
    }

    #[test]
    fn returned_and_filtered_posts_take_precedence_over_diagnostics() {
        let posts = vec![json!({"id":"1"})];
        let provider = json!({
            "data": [{"id":"1"},{"id":"2"}],
            "errors": [error("1", FORBIDDEN), error("2", NOT_FOUND)]
        });
        assert_eq!(
            rows(&provider, &posts, &["2", "1"]),
            json!([
                {"postId":"2","status":"unknown","reason":"filtered"},
                {"postId":"1","status":"available","reason":"returned"}
            ])
        );
    }

    #[test]
    fn thousand_errors_are_complete_but_overflow_disables_diagnostic_inference() {
        let posts = vec![json!({"id":"1"})];
        let mut errors = vec![error("3", NOT_FOUND); MAX_LOOKUP_ERRORS];
        let provider = json!({"data": [{"id":"1"},{"id":"2"}], "errors": errors});
        assert_eq!(
            rows(&provider, &posts, &["3", "4"]),
            json!([
                {"postId":"3","status":"unavailable","reason":"not-found"},
                {"postId":"4","status":"unknown","reason":"missing"}
            ])
        );

        errors.push(error("3", FORBIDDEN));
        let overflow = json!({"data":[{"id":"1"},{"id":"2"}], "errors":errors});
        assert_eq!(
            rows(&overflow, &posts, &["1", "2", "3", "4"]),
            json!([
                {"postId":"1","status":"available","reason":"returned"},
                {"postId":"2","status":"unknown","reason":"filtered"},
                {"postId":"3","status":"unknown","reason":"unknown"},
                {"postId":"4","status":"unknown","reason":"unknown"}
            ])
        );
    }
}
