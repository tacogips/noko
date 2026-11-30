use std::{
    fs::{self, Permissions},
    os::unix::fs::PermissionsExt,
};

use noko_plugin_x_read::{
    account_me::AccountProfile,
    post_lookup::PostLookupPage,
    recent_search::execute::{ReadOutcome, ReadPage, ResourceUsage},
};

use super::*;

fn credential() -> Option<Secret> {
    Some(Secret::new("synthetic-collect-bearer".to_owned()))
}

#[tokio::test]
async fn collect_dispatch_wraps_partial_lookup_and_reuses_host_cache_policy() {
    let directory = tempfile::tempdir().unwrap();
    let state = directory.path().canonicalize().unwrap();
    fs::set_permissions(&state, Permissions::from_mode(0o700)).unwrap();
    let mut requests = 0;
    let mut first_timeout = Duration::ZERO;
    let outcome = dispatch(
        &br#"{
            "version":"1",
            "options":{"mode":"lookup","ids":["901","902","903"],"maxPosts":2,
            "expectedHandle":"fictional","expectedAccount":"501"},
            "context":{"marker":"synthetic"},
            "userCache":true,"usageCache":true,"usageScope":"fixtures.lookup"
        }"#[..],
        Duration::from_secs(3),
        credential,
        || Some(state.clone()),
        async |call: ReadCall<'_>| {
            requests += 1;
            assert_eq!(call.token.expose(), "synthetic-collect-bearer");
            assert!(!call.cancel.is_cancelled());
            let page = match call.plan {
                ReadPlan::AccountMe(plan) => {
                    assert_eq!(requests, 1);
                    assert_eq!(plan.policy.retries, 0);
                    assert!(plan.policy.timeout <= Duration::from_secs(3));
                    first_timeout = plan.policy.timeout;
                    assert!(call.user_dir.is_none());
                    ReadPage::AccountMe(AccountProfile {
                        id: "501".to_owned(),
                        username: "Fictional".to_owned(),
                        name: "Fictional Account".to_owned(),
                    })
                }
                ReadPlan::PostLookup(plan) => {
                    assert_eq!(requests, 2);
                    assert_eq!(call.user_dir, Some(state.as_path()));
                    assert_eq!(plan.policy.retries, 0);
                    assert!(plan.policy.timeout <= first_timeout);
                    assert_eq!(plan.request.ids(), ["901", "902"]);
                    ReadPage::PostLookup(
                        PostLookupPage::from_provider_payload(
                            json!({"data":[{"id":"902","text":"Invented post",
                                "created_at":"2026-04-05T00:00:00Z"}]}),
                            &plan.request,
                        )
                        .unwrap(),
                    )
                }
                ReadPlan::RecentSearch(_) | ReadPlan::FollowingTimeline(_) => {
                    panic!("collect lookup must never search")
                }
            };
            (
                ReadReport {
                    result: Ok(ReadOutcome::Page(page)),
                    failure: None,
                    resource_usage: Some(ResourceUsage::unclassified(Some("200".parse().unwrap()))),
                    user_memory: None,
                },
                None,
            )
        },
        persist_usage,
    )
    .await;
    assert_eq!(requests, 2);
    assert_eq!(outcome.code, 0, "{}", outcome.output);
    assert_eq!(outcome.output["ok"], true);
    let payload = &outcome.output["data"];
    assert_eq!(payload["requestedIds"], json!(["901", "902"]));
    assert_eq!(payload["returnedIds"], json!(["902"]));
    assert_eq!(payload["deferredIds"], json!(["903"]));
    assert_eq!(payload["pendingIds"], json!(["901", "903"]));
    assert_eq!(payload["accountId"], "501");
    assert_eq!(payload["complete"], false);
    assert_eq!(payload["failures"], json!([]));
    assert_eq!(payload["context"], json!({"marker":"synthetic"}));
    assert_eq!(payload["posts"][0]["id"], "902");
    assert_eq!(payload["posts"][0]["_account_id"], "501");
    assert!(payload["posts"][0]["_fetched_at"].is_string());
    assert!(payload.get("extensions").is_none());
    let journal = fs::read_to_string(state.join("x-gateway-usage-v1.jsonl")).unwrap();
    assert_eq!(journal.lines().count(), 2);
    for line in journal.lines() {
        let entry: Value = serde_json::from_str(line).unwrap();
        assert_eq!(entry["telemetryStatus"], "stored");
        assert_eq!(entry["observation"]["httpResponses"], 1);
    }
    assert!(!journal.contains("fixtures.lookup"));
    assert!(!journal.contains("synthetic-collect-bearer"));
}

#[tokio::test]
async fn collector_cancellation_stops_before_lookup() {
    let outcome = dispatch(
        &br#"{"options":{"mode":"lookup","ids":["901"],"expectedHandle":"fictional",
        "expectedAccount":"501"}}"#[..],
        Duration::from_secs(3),
        credential,
        || panic!("state is not enabled"),
        async |call: ReadCall<'_>| {
            assert!(matches!(call.plan, ReadPlan::AccountMe(_)));
            call.cancel.cancel();
            (Err(RecentSearchError::Cancelled).into(), None)
        },
        persist_usage,
    )
    .await;
    assert_eq!(outcome.code, XErrorCode::NetworkFailure.exit_code());
}

#[tokio::test]
async fn waiting_for_optional_usage_cannot_hide_the_completed_lookup_page() {
    let requests = std::cell::Cell::new(0);
    let outcome = dispatch(
        &br#"{"options":{"mode":"lookup","ids":["901"],"expectedHandle":"fictional",
        "expectedAccount":"501"},"usageCache":true}"#[..],
        Duration::from_millis(200),
        credential,
        || Some(std::env::temp_dir()),
        async |call: ReadCall<'_>| {
            requests.set(requests.get() + 1);
            let page = match call.plan {
                ReadPlan::AccountMe(_) => ReadPage::AccountMe(AccountProfile {
                    id: "501".to_owned(),
                    username: "fictional".to_owned(),
                    name: "Fictional Account".to_owned(),
                }),
                ReadPlan::PostLookup(plan) => ReadPage::PostLookup(
                    PostLookupPage::from_provider_payload(
                        json!({"data":[{"id":"901","text":"Invented post",
                        "created_at":"2026-04-05T00:00:00Z"}]}),
                        &plan.request,
                    )
                    .unwrap(),
                ),
                ReadPlan::RecentSearch(_) | ReadPlan::FollowingTimeline(_) => {
                    panic!("only account and lookup reads are allowed")
                }
            };
            (Ok(ReadOutcome::Page(page)).into(), None)
        },
        async |usage: UsageWrite<'_>| {
            assert_eq!(requests.get(), 2, "the cache must run after both reads");
            tokio::time::sleep_until(usage.deadline).await;
            UsageCacheStatus::Unavailable
        },
    )
    .await;
    assert_eq!(outcome.code, 0, "{}", outcome.output);
    let payload = &outcome.output["data"];
    assert_eq!(payload["returnedIds"], json!(["901"]));
    assert_eq!(payload["pendingIds"], json!([]));
    assert_eq!(payload["complete"], true);
}
