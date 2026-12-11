use std::{future::ready, time::Duration};

use noko_plugin_x_read::recent_search::{
    RecentSearchPage,
    execute::{ProviderProblem, ReadPage, RetryStopReason},
};

use super::*;

async fn dispatch_without_memory<F, T>(
    args: &[String],
    credential: impl FnOnce() -> Option<Secret>,
    execute: impl FnOnce(ReadPlan, Secret) -> F,
) -> (Outcome, bool)
where
    F: Future<Output = T>,
    T: Into<ReadReport>,
{
    dispatch(
        args,
        credential,
        || Ok(None),
        |plan, token, _| execute(plan, token),
    )
    .await
}

const DOCUMENT: &str = r#"query Fixture {
  page: searchPosts(query: "invented test phrase", sinceId: null, nextToken: "null") {
    posts { id body: text }
    pageInfo { resultCount cursor: nextToken previousToken }
  }
}"#;

#[tokio::test]
async fn query_executes_one_planned_search_and_projects_the_requested_aliases() {
    let args = [
        "--timeout-ms",
        "1234",
        "graphql",
        "query",
        DOCUMENT,
        "--json",
        "--pretty",
    ]
    .map(String::from);
    let (result, pretty) = dispatch_without_memory(
        &args,
        || Some(Secret::new("fixture-only-token".to_owned())),
        |plan, token| {
            let ReadPlan::RecentSearch(plan) = plan else {
                panic!("expected recent-search plan");
            };
            assert_eq!(token.expose(), "fixture-only-token");
            assert_eq!(plan.policy.timeout, Duration::from_millis(1234));
            assert_eq!(plan.policy.retries, 0);
            assert_eq!(
                plan.request.request_target(),
                "/2/tweets/search/recent?query=invented%20test%20phrase&max_results=10&next_token=null&tweet.fields=note_tweet"
            );
            let page = RecentSearchPage::from_provider_payload(json!({
                "data": [{"id": "100", "text": "synthetic text", "extra": "unselected"}],
                "meta": {"result_count": 1}
            }))
            .expect("invented provider response");
            ready(Ok(ReadOutcome::Page(ReadPage::RecentSearch(page))))
        },
    )
    .await;
    assert!(pretty);
    assert_eq!(result.code, 0);
    assert_eq!(
        result.output,
        json!({"ok": true, "data": {"data": {"page": {
            "posts": [{"id": "100", "body": "synthetic text"}],
            "pageInfo": {"resultCount": 1, "cursor": null, "previousToken": null}
        }}}})
    );
}

#[tokio::test]
async fn default_output_is_the_graphql_result_with_the_default_deadline() {
    let args = [
        "graphql",
        "query",
        r#"{ searchPosts(query: "invented") { pageInfo { nextToken } } }"#,
    ]
    .map(String::from);
    let (outcome, pretty) = dispatch_without_memory(
        &args,
        || Some(Secret::new("fixture-only-token".to_owned())),
        |plan, _| {
            let ReadPlan::RecentSearch(plan) = plan else {
                panic!("expected recent-search plan");
            };
            assert_eq!(plan.policy.timeout, Duration::from_secs(30));
            let page = RecentSearchPage::from_provider_payload(json!({
                "meta": {"result_count": 0, "next_token": "opaque+/%2F=="}
            }))
            .expect("invented provider response");
            ready(Ok(ReadOutcome::Page(ReadPage::RecentSearch(page))))
        },
    )
    .await;
    assert!(!pretty);
    assert_eq!(outcome.code, 0);
    assert_eq!(
        outcome.output,
        json!({"data": {"searchPosts": {"pageInfo": {"nextToken": "opaque+/%2F=="}}}})
    );
}

#[tokio::test]
async fn invalid_or_unsupported_commands_do_not_resolve_auth_or_execute() {
    for (args, expected) in [
        (vec!["graphql", "query"], XErrorCode::ValidationError),
        (
            vec![
                "graphql",
                "query",
                "{ searchPosts(query: 7) { posts { id } } }",
            ],
            XErrorCode::ValidationError,
        ),
        (
            vec![
                "graphql",
                "query",
                "{ searchPosts(query: \"invented\") { posts } }",
            ],
            XErrorCode::ValidationError,
        ),
        (
            vec!["graphql", "query", DOCUMENT, "--retry", "2"],
            XErrorCode::ValidationError,
        ),
        (
            vec![
                "graphql",
                "query",
                "query Q($q: String!) { searchPosts(query: $q) { posts { id } } }",
            ],
            XErrorCode::Unsupported,
        ),
        (
            vec!["graphql", "query", "mutation { postCreate { id } }"],
            XErrorCode::Unsupported,
        ),
        (
            vec!["graphql", "query", "{ post(id: \"1\") { id } }"],
            XErrorCode::Unsupported,
        ),
    ] {
        let args = args.into_iter().map(String::from).collect::<Vec<_>>();
        let (outcome, _) = dispatch_without_memory(
            &args,
            || panic!("credential source must remain unused"),
            |_, _| -> std::future::Ready<Result<ReadOutcome, RecentSearchError>> {
                panic!("executor must remain unused");
            },
        )
        .await;
        assert_eq!(outcome, error(expected));
    }
}

#[tokio::test]
async fn provider_error_uses_only_the_stable_cli_code() {
    let args = ["graphql", "query", DOCUMENT].map(String::from);
    let (result, _) = dispatch_without_memory(
        &args,
        || Some(Secret::new("fixture-only-token".to_owned())),
        |_, _| {
            ready(Err(RecentSearchError::InvalidPayload(
                "invented untrusted provider diagnostic",
            )))
        },
    )
    .await;
    assert_eq!(result, error(XErrorCode::UpstreamFailure));
}

#[tokio::test]
async fn monthly_spend_cap_preserves_permission_exit_and_adds_only_the_safe_marker() {
    let args = ["graphql", "query", DOCUMENT].map(String::from);
    let forbidden = "403".parse().unwrap();
    for response in [
        Ok(ReadOutcome::ProviderFailureWithProblem(
            forbidden,
            ProviderProblem::SpendCapReached,
        )),
        Err(RecentSearchError::ProviderStatusWithProblem(
            forbidden,
            ProviderProblem::SpendCapReached,
        )),
    ] {
        let (outcome, _) = dispatch_without_memory(
            &args,
            || Some(Secret::new("fixture-only-token".to_owned())),
            |_, _| {
                ready(ReadReport {
                    result: response,
                    failure: Some(RetryDiagnostics {
                        request_attempts: 1,
                        retry_attempts: 0,
                        backoff_ms: 0,
                        stop_reason: RetryStopReason::NonRetryable,
                        http_status: Some(forbidden),
                        retryable: false,
                    }),
                    resource_usage: Some(ResourceUsage::unclassified(Some(forbidden))),
                    user_memory: None,
                })
            },
        )
        .await;
        assert_eq!(outcome.code, XErrorCode::PermissionDenied.exit_code());
        assert_eq!(
            outcome.output,
            json!({"ok": false, "error": {
                "code": "PERMISSION_DENIED",
                "providerProblem": "spend-cap-reached",
                "httpStatus": 403,
                "requestAttempts": 1,
                "retryAttempts": 0,
                "backoffMs": 0,
                "retryStopReason": "non-retryable",
                "retryable": false,
                "resourceUsage": {
                    "version": 1, "basis": "upstream-response", "billingStatus": "not-reported",
                    "httpResponses": 1, "successfulResponses": 0, "unclassifiedResources": 1,
                    "resources": []
                }
            }})
        );
    }
}

#[tokio::test]
async fn reader_dispatch_reports_workflow_owned_retries_without_inventing_sleep() {
    let args = ["graphql", "query", DOCUMENT].map(String::from);
    let throttled = "429".parse().unwrap();
    for (status, failure, category) in [
        (
            throttled,
            RecentSearchError::ProviderStatus(throttled),
            XErrorCode::RateLimited,
        ),
        (
            "200".parse().unwrap(),
            RecentSearchError::ResponseBody,
            XErrorCode::UpstreamFailure,
        ),
    ] {
        let (outcome, _) = dispatch_without_memory(
            &args,
            || Some(Secret::new("fixture-only-token".to_owned())),
            |_, _| {
                ready(ReadReport {
                    result: Err(failure),
                    failure: Some(RetryDiagnostics {
                        request_attempts: 1,
                        retry_attempts: 0,
                        backoff_ms: 0,
                        stop_reason: RetryStopReason::RetryDisabled,
                        http_status: Some(status),
                        retryable: true,
                    }),
                    resource_usage: None,
                    user_memory: None,
                })
            },
        )
        .await;
        assert_eq!(outcome.code, category.exit_code());
        assert_eq!(
            outcome.output,
            json!({"ok": false, "error": {
                "code": category.as_str(),
                "httpStatus": status.as_u16(),
                "requestAttempts": 1,
                "retryAttempts": 0,
                "backoffMs": 0,
                "retryStopReason": "retry-disabled",
                "retryable": true
            }})
        );
    }
}

#[tokio::test]
async fn successful_resource_observations_live_inside_the_graphql_extensions() {
    let document = r#"{ searchPosts(query: "invented") { pageInfo { resultCount } } }"#;
    for wrapped in [false, true] {
        let mut args = ["graphql", "query", document].map(String::from).to_vec();
        if wrapped {
            args.push("--json".into());
        }
        let (outcome, _) = dispatch_without_memory(
            &args,
            || Some(Secret::new("fixture-only-token".to_owned())),
            |_, _| {
                let page = RecentSearchPage::from_provider_payload(json!({"data": []})).unwrap();
                ready(ReadReport {
                    result: Ok(ReadOutcome::Page(ReadPage::RecentSearch(page))),
                    failure: None,
                    resource_usage: Some(ResourceUsage::unclassified(Some("200".parse().unwrap()))),
                    user_memory: None,
                })
            },
        )
        .await;
        let graphql = json!({
            "data": {"searchPosts": {"pageInfo": {"resultCount": 0}}},
            "extensions": {"resourceUsage": {
                "version": 1, "basis": "upstream-response", "billingStatus": "not-reported",
                "httpResponses": 1, "successfulResponses": 1, "unclassifiedResources": 1,
                "resources": []
            }}
        });
        assert_eq!(outcome.code, 0);
        assert_eq!(
            outcome.output,
            if wrapped {
                json!({"ok": true, "data": graphql})
            } else {
                graphql
            }
        );
    }
}

#[test]
fn runtime_memory_reads_only_the_declared_legacy_parts() {
    let mut keys = Vec::new();
    let memory = read_user_memory(|key| {
        keys.push(key.to_owned());
        Ok(match key {
            "X_GW_USER_MEMORY_PARTS" => Some("2".to_owned()),
            "X_GW_USER_MEMORY_JSON_0" => Some(r#"[{"id":"100","#.to_owned()),
            "X_GW_USER_MEMORY_JSON_1" => Some(r#""username":"fixture_cache"}]"#.to_owned()),
            _ => panic!("unexpected environment key lookup"),
        })
    })
    .unwrap()
    .unwrap();
    assert_eq!(memory.get("100").unwrap().username(), "fixture_cache");
    assert_eq!(
        keys,
        [
            "X_GW_USER_MEMORY_PARTS",
            "X_GW_USER_MEMORY_JSON_0",
            "X_GW_USER_MEMORY_JSON_1"
        ]
    );
}

#[tokio::test]
async fn opted_in_graphql_success_emits_only_the_delta_and_unavailable_count() {
    use noko_plugin_x_core::memory::UserMetadata;
    use noko_plugin_x_read::recent_search::execute::UserMemoryReport;

    let document = r#"{ page: searchPosts(query: "invented") {
        posts { id author { id username name } }
    } }"#;
    let args = ["graphql", "query", document, "--json"].map(String::from);
    let cached = UserMemory::from_json(
        r#"[{"id":"100","username":"cached_only","name":"Synthetic cached profile"}]"#,
    )
    .unwrap();
    let (outcome, _) = dispatch(
        &args,
        || Some(Secret::new("fixture-only-token".to_owned())),
        || Ok(Some(cached)),
        |plan, _, memory| {
            assert!(matches!(plan, ReadPlan::RecentSearch(_)));
            assert_eq!(
                memory.unwrap().get("100").unwrap().username(),
                "cached_only"
            );
            let page = RecentSearchPage::from_provider_payload(json!({"data": []})).unwrap();
            ready(ReadReport {
                result: Ok(ReadOutcome::Page(ReadPage::RecentSearch(page))),
                failure: None,
                resource_usage: Some(ResourceUsage::unclassified(Some("200".parse().unwrap()))),
                user_memory: Some(UserMemoryReport {
                    delta: vec![
                        UserMetadata::new(
                            "200".into(),
                            "learned".into(),
                            Some("Synthetic new profile".into()),
                        )
                        .unwrap(),
                    ],
                    unavailable_count: 1,
                }),
            })
        },
    )
    .await;
    assert_eq!(outcome.code, 0);
    let graphql = &outcome.output["data"];
    assert_eq!(graphql["data"]["page"]["posts"], json!([]));
    assert_eq!(
        graphql["extensions"]["userMemory"],
        json!([{"id":"200","username":"learned","name":"Synthetic new profile"}])
    );
    assert_eq!(graphql["extensions"]["userMemoryUnavailableCount"], 1);
    assert_eq!(graphql["extensions"]["resourceUsage"]["httpResponses"], 1);
    assert!(
        !outcome
            .output
            .to_string()
            .contains("Synthetic cached profile")
    );
}

#[tokio::test]
async fn opted_in_empty_memory_reports_empty_delta_but_failures_emit_no_profiles() {
    use noko_plugin_x_core::memory::UserMetadata;
    use noko_plugin_x_read::recent_search::execute::UserMemoryReport;

    let args = ["graphql", "query", DOCUMENT].map(String::from);
    let credential = || Some(Secret::new("fixture-only-token".to_owned()));
    let memory = || Ok(Some(UserMemory::from_json("[]").unwrap()));
    let (success, _) = dispatch(&args, credential, memory, |_, _, _| {
        let page = RecentSearchPage::from_provider_payload(json!({"data": []})).unwrap();
        ready(Ok(ReadOutcome::Page(ReadPage::RecentSearch(page))))
    })
    .await;
    assert_eq!(success.code, 0);
    assert_eq!(success.output["extensions"]["userMemory"], json!([]));
    assert_eq!(
        success.output["extensions"]["userMemoryUnavailableCount"],
        0
    );

    let (failure, _) = dispatch(&args, credential, memory, |_, _, _| {
        ready(ReadReport {
            result: Err(RecentSearchError::ResponseBody),
            failure: None,
            resource_usage: None,
            user_memory: Some(UserMemoryReport {
                delta: vec![
                    UserMetadata::new(
                        "200".into(),
                        "synthetic".into(),
                        Some("Synthetic hidden profile".into()),
                    )
                    .unwrap(),
                ],
                unavailable_count: 1,
            }),
        })
    })
    .await;
    assert_eq!(failure, error(XErrorCode::UpstreamFailure));
}

#[tokio::test]
async fn account_me_projects_user_context_without_loading_author_memory() {
    use noko_plugin_x_read::account_me::AccountProfile;

    let args = [
        "--timeout-ms",
        "1200",
        "graphql",
        "query",
        "{ self: accountMe { accountId: id handle: username } }",
        "--json",
    ]
    .map(String::from);
    let (outcome, _) = dispatch(
        &args,
        || Some(Secret::new("synthetic-user-context-bearer".to_owned())),
        || panic!("account profile must not load author memory"),
        |plan, token, memory| {
            let ReadPlan::AccountMe(plan) = plan else {
                panic!("expected accountMe plan");
            };
            assert_eq!(plan.policy.timeout, Duration::from_millis(1200));
            assert_eq!(plan.policy.retries, 0);
            assert_eq!(token.expose(), "synthetic-user-context-bearer");
            assert!(memory.is_none());
            let profile = AccountProfile::from_provider_payload(json!({
                "data":{"id":"901","username":"fixture_account","name":"Invented profile name"}
            }))
            .expect("synthetic account profile");
            let mut usage = ResourceUsage::unclassified(Some("200".parse().unwrap()));
            usage.unclassified_resources = 0;
            ready(ReadReport {
                result: Ok(ReadOutcome::Page(ReadPage::AccountMe(profile))),
                failure: None,
                resource_usage: Some(usage),
                user_memory: None,
            })
        },
    )
    .await;
    assert_eq!(outcome.code, 0);
    assert_eq!(
        outcome.output,
        json!({"ok":true,"data":{
            "data":{"self":{"accountId":"901","handle":"fixture_account"}},
            "extensions":{"resourceUsage":{
                "version":1,"basis":"upstream-response","billingStatus":"not-reported",
                "httpResponses":1,"successfulResponses":1,"unclassifiedResources":0,"resources":[]
            }}
        }})
    );
}

#[tokio::test]
async fn account_me_keeps_provider_auth_failures_static() {
    let args = ["graphql", "query", "{ accountMe { id } }"].map(String::from);
    for (status, category) in [
        ("401", XErrorCode::AuthInvalid),
        ("403", XErrorCode::PermissionDenied),
    ] {
        let (outcome, _) = dispatch(
            &args,
            || Some(Secret::new("synthetic-denied-user-bearer".to_owned())),
            || panic!("account profile must not load author memory"),
            |plan, _, memory| {
                assert!(matches!(plan, ReadPlan::AccountMe(_)));
                assert!(memory.is_none());
                let status = status.parse().unwrap();
                ready(ReadReport {
                    result: Err(RecentSearchError::ProviderStatus(status)),
                    failure: Some(RetryDiagnostics {
                        request_attempts: 1,
                        retry_attempts: 0,
                        backoff_ms: 0,
                        stop_reason: RetryStopReason::NonRetryable,
                        http_status: Some(status),
                        retryable: false,
                    }),
                    resource_usage: None,
                    user_memory: None,
                })
            },
        )
        .await;
        assert_eq!(outcome.code, category.exit_code());
        assert_eq!(
            outcome.output,
            json!({"ok":false,"error":{
                "code":category.as_str(),"httpStatus":status.parse::<u16>().unwrap(),
                "requestAttempts":1,"retryAttempts":0,"backoffMs":0,
                "retryStopReason":"non-retryable","retryable":false
            }})
        );
    }
}

#[tokio::test]
async fn literal_following_timeline_keeps_aliases_and_legacy_memory_exchange() {
    use noko_plugin_x_core::memory::UserMetadata;
    use noko_plugin_x_read::recent_search::execute::UserMemoryReport;

    let arguments = [
        "--json",
        "graphql",
        "query",
        "{ feed: followingTimeline(maxResults: 5) { posts { postId: id } pageInfo { nextToken } } }",
    ]
    .map(str::to_owned);
    let (result, _) = dispatch(
        &arguments,
        || Some(Secret::new("synthetic-timeline-token".to_owned())),
        || {
            Ok(Some(
                UserMemory::from_json(r#"[{"id":"999","username":"cached_fixture"}]"#).unwrap(),
            ))
        },
        |plan, _, memory| {
            let ReadPlan::FollowingTimeline(plan) = plan else {
                panic!("expected following timeline aggregate");
            };
            assert_eq!(plan.policy.retries, 0);
            assert_eq!(
                memory.unwrap().get("999").unwrap().username(),
                "cached_fixture"
            );
            let page = RecentSearchPage::from_provider_payload(json!({
                "data":[{"id":"911","text":"invented post"}],"meta":{"result_count":1}
            }))
            .unwrap();
            ready(ReadReport {
                result: Ok(ReadOutcome::Page(ReadPage::FollowingTimeline(page))),
                user_memory: Some(UserMemoryReport {
                    delta: vec![
                        UserMetadata::new("801".into(), "learned_fixture".into(), None).unwrap(),
                    ],
                    unavailable_count: 1,
                }),
                failure: None,
                resource_usage: None,
            })
        },
    )
    .await;
    assert_eq!(result.code, 0, "{}", result.output);
    assert_eq!(
        result.output,
        json!({"ok":true,"data":{
            "data":{"feed":{"posts":[{"postId":"911"}],"pageInfo":{"nextToken":null}}},
            "extensions":{"userMemory":[{"id":"801","username":"learned_fixture"}],
                          "userMemoryUnavailableCount":1}
        }}),
    );
}

#[test]
fn non_stream_output_scrubs_bearer_echo_and_fails_closed() {
    let input =
        serde_json::json!({"ok": true, "data": {"post": "prefix bearer-valuebearer-value suffix"}})
            .to_string();
    let output = super::scrub_output(&input, Some("bearer-value")).unwrap();
    assert!(!output.contains("bearer-value"));
    assert!(serde_json::from_str::<serde_json::Value>(&output).is_ok());
    assert_eq!(
        super::scrub_output(r#"{"data":null}"#, Some("null")),
        Err(noko_redact::RedactionFailure)
    );
}

#[test]
fn output_text_has_sorted_keys() {
    let value = || json!({"z": 1, "a": {"y": 2, "b": 3}});
    assert_eq!(output_text(value(), false), r#"{"a":{"b":3,"y":2},"z":1}"#);
    assert_eq!(
        output_text(value(), true),
        "{\n  \"a\": {\n    \"b\": 3,\n    \"y\": 2\n  },\n  \"z\": 1\n}"
    );
}
