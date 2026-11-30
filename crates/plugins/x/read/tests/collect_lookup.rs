//! Offline wire and output contracts for exact-ID collection.

use std::{future::Future, pin::Pin, sync::Arc, time::Duration};

use bytes::Bytes;
use http::{Request, header::AUTHORIZATION};
use hyper::body::Incoming;
use noko_clock::{FakeClock, InstantUtc};
use noko_httpx::{HttpDoer, HttpxClient, HttpxError};
use noko_plugin_x_core::env::Secret;
use noko_plugin_x_read::{
    collect::{CollectError, LookupCollection},
    recent_search::execute::{ApiOrigin, ReadExecutor, RecentSearchError},
    sdk_reader::ReadPlan,
};
use serde_json::{Value, json};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};

const TOKEN: &str = "fixture-collection-token";
const START: &str = "2024-01-01T00:00:00Z";
const END: &str = "2024-01-01T02:00:00Z";
const CREATED: &str = "2024-01-01T01:00:00Z";
const FETCHED: &str = "2024-01-02T03:04:05Z";
const MISSING: &str = "https://api.x.com/2/problems/resource-not-found";

struct Loopback {
    origin: String,
    http: HttpxClient,
}

impl HttpDoer for Loopback {
    fn execute<'a>(
        &'a self,
        mut request: Request<Bytes>,
        cancel: &'a CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<http::Response<Incoming>, HttpxError>> + Send + 'a>>
    {
        assert_eq!(request.uri().scheme_str(), Some("https"));
        assert_eq!(request.uri().host(), Some("api.x.com"));
        assert!(request.headers()[AUTHORIZATION].is_sensitive());
        assert!(request.body().is_empty());
        let target = request.uri().path_and_query().unwrap();
        *request.uri_mut() = format!("{}{target}", self.origin).parse().unwrap();
        self.http.execute(request, cancel)
    }
}

fn executor(server: &MockServer) -> ReadExecutor {
    ReadExecutor::with_client(
        ApiOrigin::X,
        Arc::new(Loopback {
            origin: server.uri(),
            http: HttpxClient::default(),
        }),
    )
}

fn options(ids: &[&str]) -> Value {
    json!({"mode":"lookup","expectedAccount":"7","expectedHandle":"OwNeR","ids":ids,
        "start":START,"end":END})
}

fn post(id: &str, created: &str, text: &str) -> Value {
    json!({"id":id,"created_at":created,"text":text})
}

fn clock() -> FakeClock {
    FakeClock::new(FETCHED.parse::<InstantUtc>().unwrap())
}

fn deadline() -> Instant {
    Instant::now() + Duration::from_secs(4)
}

async fn owner(server: &MockServer, id: &str, calls: u64) {
    Mock::given(method("GET"))
        .and(path("/2/users/me"))
        .and(query_param("user.fields", "id,name,username"))
        .and(header("authorization", format!("Bearer {TOKEN}")))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(json!({"data":{"id":id,"username":"owner","name":"Fixture Owner"}})),
        )
        .expect(calls)
        .mount(server)
        .await;
}

async fn run(
    collection: &LookupCollection,
    server: &MockServer,
) -> Result<noko_plugin_x_read::collect::LookupCollectionOutput, CollectError> {
    collection
        .collect(
            &executor(server),
            &Secret::new(TOKEN.to_owned()),
            &clock(),
            deadline(),
            &CancellationToken::new(),
        )
        .await
}

#[tokio::test]
async fn provider_order_and_exact_pending_deferred_order_with_selected_metadata() {
    let server = MockServer::start().await;
    owner(&server, "7", 1).await;
    let mut item = post("103", CREATED, "second known root");
    item["entities"] = json!({"urls":[
        {"url":"https://t.example.test/1","expanded_url":"https://status.example.test/103",
         "display_url":"status/103"},
        {"url":"https://@status.example.test"},
        {"url":"https:///status.example.test"},
        {"url":"javascript:fixture"}
    ]});
    item["referenced_tweets"] = json!([{"id":"109","type":"quoted"}]);
    Mock::given(method("GET"))
        .and(path("/2/tweets"))
        .and(query_param("ids", "101,102,103"))
        .and(query_param(
            "tweet.fields",
            "attachments,author_id,created_at,entities,note_tweet,referenced_tweets",
        ))
        .and(query_param(
            "expansions",
            "author_id,attachments.media_keys,referenced_tweets.id",
        ))
        .and(header("authorization", format!("Bearer {TOKEN}")))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "data":[item,post("101",START,"first requested")],
            "includes":{"tweets":[post("109",CREATED,"nested quote")]},
            "errors":[{"type":MISSING,"resource_type":"tweet","resource_id":"102"}]
        })))
        .expect(1)
        .mount(&server)
        .await;
    let mut config = options(&["101", "102", "103", "104"]);
    config["maxPosts"] = json!(3);
    config["includeStatusLinks"] = json!(true);
    config["includeCoverageMetadata"] = json!(true);
    let collection = LookupCollection::parse(&config, 8_000_000).unwrap();
    let result = run(&collection, &server).await.unwrap();
    assert_eq!(result.requested_ids, ["101", "102", "103"]);
    assert_eq!(result.returned_ids, ["101", "103"]);
    assert_eq!(result.deferred_ids, ["104"]);
    assert_eq!(result.pending_ids, ["102", "104"]);
    assert_eq!(result.account_id, "7");
    assert!(!result.complete);
    assert!(result.failures.is_empty());
    assert_eq!(result.posts[0]["id"], "103");
    assert_eq!(result.posts[1]["id"], "101");
    assert_eq!(result.posts[0]["quote"]["id"], "109");
    assert_eq!(result.posts[0]["quote"]["referenceCoverageComplete"], true);
    assert_eq!(result.posts[0]["_fetched_at"], FETCHED);
    assert_eq!(result.posts[0]["_account_id"], "7");
    assert_eq!(
        result.posts[0]["urlEntities"],
        json!([{
            "url":"https://t.example.test/1", "expandedUrl":"https://status.example.test/103",
            "displayUrl":"status/103", "source":"entities"
        }])
    );
    assert_eq!(server.received_requests().await.unwrap().len(), 2);
    server.verify().await;
}

#[tokio::test]
async fn mismatched_owner_stops_paid_lookup_and_empty_collection_stays_local() {
    let server = MockServer::start().await;
    owner(&server, "8", 1).await;
    let collection = LookupCollection::parse(&options(&["101"]), 8_000_000).unwrap();
    assert_eq!(
        run(&collection, &server).await,
        Err(CollectError::AccountMismatch)
    );
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
    server.verify().await;

    let empty = LookupCollection::parse(&options(&[]), 8192).unwrap();
    assert!(!empty.requires_provider());
    let result = empty
        .collect_with(
            &clock(),
            Instant::now(),
            &CancellationToken::new(),
            async |_| panic!("empty collector called provider"),
        )
        .await
        .unwrap();
    assert_eq!(
        serde_json::to_value(result).unwrap(),
        json!({
            "accountId":"7","posts":[],"requestedIds":[],"deferredIds":[],"returnedIds":[],"pendingIds":[],
            "complete":true,"failures":[]
        })
    );
}

#[tokio::test]
async fn strict_bad_batches_remain_pending_and_status_diagnostics_exclude_provider_text() {
    for (status, response, admitted_empty) in [
        (
            200,
            json!({"data":[post("101",CREATED,"valid"),post("105",CREATED,"unrelated")]}),
            false,
        ),
        (
            200,
            json!({"data":[post("101",CREATED,"valid"),post("101",CREATED,"duplicate")]}),
            false,
        ),
        (
            200,
            json!({"data":[post("101",END,"exclusive upper bound")]}),
            false,
        ),
        (200, json!({}), false),
        (200, json!({"errors":[{}]}), false),
        (
            200,
            json!({"errors":[{"type":MISSING,"resource_type":"tweet","resource_id":"101"}]}),
            true,
        ),
        (
            403,
            json!({"detail":"invented private provider detail"}),
            false,
        ),
    ] {
        let server = MockServer::start().await;
        owner(&server, "7", 1).await;
        Mock::given(method("GET"))
            .and(path("/2/tweets"))
            .respond_with(ResponseTemplate::new(status).set_body_json(response))
            .expect(1)
            .mount(&server)
            .await;
        let collection = LookupCollection::parse(&options(&["101", "102"]), 8_000_000).unwrap();
        let output = run(&collection, &server).await.unwrap();
        assert!(output.posts.is_empty());
        assert_eq!(output.pending_ids, ["101", "102"]);
        assert!(output.returned_ids.is_empty());
        assert_eq!(output.accepts_author_write(), admitted_empty);
        if admitted_empty {
            assert!(output.failures.is_empty());
        } else {
            assert_eq!(output.failures[0]["code"], "lookup-unavailable");
        }
        if status == 403 {
            assert_eq!(
                output.failures[0]["diagnostics"],
                json!({
                   "code":"PERMISSION_DENIED","httpStatus":403,"requestAttempts":1,
                   "retryAttempts":0,"retryable":false,"retryStopReason":"non-retryable","backoffMs":0
                })
            );
        }
        assert!(
            !serde_json::to_string(&output)
                .unwrap()
                .contains("private provider")
        );
        assert_eq!(server.received_requests().await.unwrap().len(), 2);
    }
}

#[tokio::test]
async fn one_large_root_does_not_hold_a_small_neighbor() {
    let server = MockServer::start().await;
    owner(&server, "7", 1).await;
    Mock::given(path("/2/tweets"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "data":[post("101",CREATED,&"a".repeat(300_000)),post("102",CREATED,"small but valid")]
        })))
        .expect(1)
        .mount(&server)
        .await;
    let output = run(
        &LookupCollection::parse(&options(&["101", "102"]), 200_000).unwrap(),
        &server,
    )
    .await
    .unwrap();
    assert_eq!(output.returned_ids, ["102"]);
    assert_eq!(output.pending_ids, ["101"]);
    assert!(output.accepts_author_write());
    assert_eq!(
        output.failures,
        [json!({"stage":"lookup","code":"lookup-body-budget","count":1})]
    );
    assert!(serde_json::to_vec(&output).unwrap().len() < 200_000);
    assert_eq!(output.posts[0]["text"], "small but valid");
    assert!(output.posts[0].get("urlEntities").is_none());
    assert!(output.posts[0].get("mediaAvailability").is_none());
}

#[cfg(unix)]
#[tokio::test]
async fn author_cache_cold_and_warm_each_make_only_account_and_exact_lookup_requests() {
    use noko_plugin_x_read::author_cache::{AuthorCacheStatus, execute_cached_read_deferred};
    use std::{fs, os::unix::fs::PermissionsExt as _};

    let temp = tempfile::tempdir().unwrap();
    let state = temp.path().canonicalize().unwrap();
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
    let collection = LookupCollection::parse(&options(&["101", "102"]), 8_000_000).unwrap();
    let token = Secret::new(TOKEN.to_owned());
    let clock = clock();
    let cancel = CancellationToken::new();
    for cold in [true, false] {
        let server = MockServer::start().await;
        owner(&server, "7", 1).await;
        let mut first = post("101", CREATED, "known author");
        first["author_id"] = json!("71");
        let mut second = post("102", CREATED, "unresolved author");
        second["author_id"] = json!("72");
        let mut response = json!({"data":[first,second]});
        if cold {
            response["includes"] =
                json!({"users":[{"id":"71","username":"cached_fixture","name":"Fixture Author"}]});
        }
        Mock::given(method("GET"))
            .and(path("/2/tweets"))
            .and(query_param(
                "expansions",
                "author_id,attachments.media_keys,referenced_tweets.id",
            ))
            .and(query_param("user.fields", "id,name,username"))
            .respond_with(ResponseTemplate::new(200).set_body_json(response))
            .expect(1)
            .mount(&server)
            .await;
        let executor = executor(&server);
        let mut pending = None;
        let result = collection
            .collect_with(&clock, deadline(), &cancel, async |plan| {
                let deferred =
                    execute_cached_read_deferred(&state, &executor, &plan, &token, &cancel, &clock)
                        .await;
                if deferred.pending_write.is_some() {
                    pending = deferred.pending_write;
                }
                deferred.report
            })
            .await
            .unwrap();
        assert!(result.accepts_author_write());
        assert!(result.complete);
        assert_eq!(result.posts[0]["author"]["username"], "cached_fixture");
        assert!(result.posts[1]["author"].is_null());
        if cold {
            assert_eq!(pending.unwrap().finish().await, AuthorCacheStatus::Ok);
        } else {
            assert!(pending.is_none());
        }
        let requests = server.received_requests().await.unwrap();
        let paths: Vec<_> = requests.iter().map(|request| request.url.path()).collect();
        assert_eq!(paths, ["/2/users/me", "/2/tweets"]);
        server.verify().await;
    }
}

#[tokio::test]
async fn cancellation_propagates_and_both_operations_share_one_deadline() {
    let collection = LookupCollection::parse(&options(&["101"]), 8_000_000).unwrap();
    let cancelled = CancellationToken::new();
    cancelled.cancel();
    assert_eq!(
        collection
            .collect_with(&clock(), deadline(), &cancelled, async |_| panic!(
                "cancelled turn dispatched"
            ))
            .await,
        Err(CollectError::Cancelled)
    );

    let owner = || {
        use noko_plugin_x_read::{
            account_me::AccountProfile,
            recent_search::execute::{ReadOutcome, ReadPage, ReadReport},
        };
        ReadReport::from(Ok(ReadOutcome::Page(ReadPage::AccountMe(AccountProfile {
            id: "7".to_owned(),
            username: "owner".to_owned(),
            name: "fixture".to_owned(),
        }))))
    };
    let mut deadlines = Vec::new();
    let started = Instant::now();
    let deadline = started + Duration::from_millis(160);
    let output = collection
        .collect_with(
            &clock(),
            deadline,
            &CancellationToken::new(),
            async |plan| match plan {
                ReadPlan::AccountMe(plan) => {
                    deadlines.push(plan.policy.timeout);
                    tokio::time::sleep(Duration::from_millis(50)).await;
                    owner()
                }
                ReadPlan::PostLookup(plan) => {
                    deadlines.push(plan.policy.timeout);
                    std::future::pending().await
                }
                ReadPlan::RecentSearch(_) | ReadPlan::FollowingTimeline(_) => {
                    panic!("unrelated read")
                }
            },
        )
        .await
        .unwrap();
    assert_eq!(output.pending_ids, ["101"]);
    assert_eq!(output.failures[0]["diagnostics"]["code"], "NETWORK_FAILURE");
    assert_eq!(deadlines.len(), 2);
    assert!(deadlines[1] < deadlines[0]);
    assert!(deadlines[0] <= Duration::from_millis(160));

    let result = collection
        .collect_with(
            &clock(),
            Instant::now() + Duration::from_secs(3),
            &CancellationToken::new(),
            async |plan| match plan {
                ReadPlan::AccountMe(_) => owner(),
                ReadPlan::PostLookup(_) => Err(RecentSearchError::Cancelled).into(),
                ReadPlan::RecentSearch(_) | ReadPlan::FollowingTimeline(_) => {
                    panic!("unrelated read")
                }
            },
        )
        .await;
    assert_eq!(result, Err(CollectError::Cancelled));
}

#[test]
fn invalid_config_and_unusable_output_budget_fail_before_transport() {
    for patch in [
        json!({"mode":"author"}),
        json!({"ids":["101","101"]}),
        json!({"ids":[101]}),
        json!({"ids":[null]}),
        json!({"ids":["spray"]}),
        json!({"ids":["1".repeat(33)]}),
        json!({"ids":vec!["1";5001]}),
        json!({"expectedAccount":7}),
        json!({"expectedHandle":"wrong handle"}),
        json!({"start":END}),
        json!({"end":null}),
        json!({"maxPosts":0}),
        json!({"maxPosts":101}),
        json!({"includeCoverageMetadata":1}),
        json!({"unknown":true}),
    ] {
        let mut config = options(&["101"]);
        config
            .as_object_mut()
            .unwrap()
            .extend(patch.as_object().unwrap().clone());
        assert!(LookupCollection::parse(&config, 8_000_000).is_err());
    }
    assert!(LookupCollection::parse(&options(&["101"]), 100).is_err());
    assert!(LookupCollection::parse(&options(&["101"]), 8_000_001).is_err());
    assert!(LookupCollection::parse(&options(&[&"1".repeat(32)]), 8_000_000).is_ok());
}
