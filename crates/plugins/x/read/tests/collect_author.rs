//! Offline contracts for author collection dispatch and checkpoint orchestration.

use std::{fs, future::Future, os::unix::fs::PermissionsExt, pin::Pin, sync::Arc, time::Duration};

use bytes::Bytes;
use http::{Request, header::AUTHORIZATION};
use hyper::body::Incoming;
use noko_clock::{FakeClock, InstantUtc};
use noko_httpx::{HttpDoer, HttpxClient, HttpxError};
use noko_plugin_x_core::env::Secret;
use noko_plugin_x_read::{
    account_me::AccountProfile,
    author_cache::execute_cached_read_deferred,
    collect::{AuthorCollection, CollectError},
    recent_search::{
        PageInfo, RecentSearchPage,
        execute::{ApiOrigin, ReadExecutor, ReadOutcome, ReadPage, ReadReport, RecentSearchError},
    },
    sdk_reader::ReadPlan,
};
use serde_json::{Value, json};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path, query_param},
};

const START: &str = "2026-10-22T00:00:00+00:00";
const END: &str = "2026-10-22T01:00:00+00:00";
const HEAD_END: &str = "2026-10-22T02:00:00+00:00";
const CREATED: &str = "2026-10-22T00:30:00Z";
const NOW: &str = "2026-10-23T00:00:00Z";
const BUDGET: usize = 8_000_000;

struct Loopback {
    origin: String,
    client: HttpxClient,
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
        let target = request.uri().path_and_query().unwrap();
        *request.uri_mut() = format!("{}{target}", self.origin).parse().unwrap();
        self.client.execute(request, cancel)
    }
}

fn fixture() -> Value {
    json!({
        "expectedHandle":"fixture_owner","authorHandles":["fixture_amber","fixture_cobalt"],
        "start":START,"end":END,"earliest":"2026-10-14T15:00:00+00:00",
        "pageSize":25,"maxPosts":100,
        "select":{"posts":{"id":true,"text":true,"createdAt":true},"pageInfo":{"nextToken":true}}
    })
}

fn prior(query: &str, cursor: &str) -> Value {
    json!({
        "account_id":"7","author_query":query,"since_id":"50",
        "pending_scan":{"start":START,"end":END,"since_id":"50","max_id":"90",
            "next_token":cursor,"page_size":25,"page_count":1,
            "visited_tokens":["a".repeat(64)],"recent_ids":["90"],
            "wire_start":"2026-10-22T00:00:00Z","wire_end":"2026-10-22T01:00:00Z"}
    })
}

fn clock() -> FakeClock {
    FakeClock::new(NOW.parse::<InstantUtc>().unwrap())
}

fn owner() -> ReadReport {
    Ok(ReadOutcome::Page(ReadPage::AccountMe(AccountProfile {
        id: "7".to_owned(),
        username: "Fixture_Owner".to_owned(),
        name: "Fixture User".to_owned(),
    })))
    .into()
}

fn page(id: &str, cursor: Option<&str>, created_at: &str) -> ReadReport {
    Ok(ReadOutcome::Page(ReadPage::RecentSearch(
        RecentSearchPage {
            posts: vec![json!({"id":id,"text":"fixture","createdAt":created_at})],
            page_info: PageInfo {
                result_count: 1,
                next_token: cursor.map(str::to_owned),
                previous_token: None,
                newest_id: None,
                oldest_id: None,
            },
        },
    )))
    .into()
}

fn deadline() -> Instant {
    Instant::now() + Duration::from_secs(3)
}

#[tokio::test]
async fn matching_closed_receipt_reuses_head_and_stale_failed_head_leaves_backlog_intact() {
    let token = " opaque+/= ";
    for matching in [true, false] {
        let mut options = fixture();
        options["freshPage"] = json!(true);
        options["end"] = json!(HEAD_END);
        options["requestedStart"] = json!("2026-10-21T23:00:00+00:00");
        options["earliest"] = json!(START);
        options["signatureContext"] = json!({
            "settings":{"author_handles":options["authorHandles"]}, "fields":{}
        });
        let mut previous = prior("from:fixture_amber OR from:fixture_cobalt", token);
        previous["fresh_head_receipt"] = json!({
            "version":1,"returned_count":2,"status":"complete",
            "signature":if matching { "ffec2743c8c53fbe92bd603a7b229deaa788ace866988af291ce2a600e4bea20" } else { "0" },
        });
        options["previous"] = previous;
        let mut searches = Vec::new();
        let output = AuthorCollection::parse(&options, BUDGET)
            .unwrap()
            .collect_with(
                &clock(),
                deadline(),
                &CancellationToken::new(),
                async |plan| match plan {
                    ReadPlan::AccountMe(_) => owner(),
                    ReadPlan::RecentSearch(plan) => {
                        let arguments = plan.request.query_parameters();
                        let cursor = arguments
                            .iter()
                            .find(|pair| pair.0 == "next_token")
                            .map(|pair| pair.1.to_string());
                        searches.push(cursor.clone());
                        if cursor.is_none() {
                            Err(RecentSearchError::Transport).into()
                        } else {
                            page("101", Some("backlog-next"), CREATED)
                        }
                    }
                    ReadPlan::PostLookup(_) | ReadPlan::FollowingTimeline(_) => {
                        panic!("unrelated read")
                    }
                },
            )
            .await
            .unwrap();
        let data = output.payload;
        assert_eq!(data["posts"][0]["id"], "101");
        assert_eq!(
            data["checkpoint"]["pending_scan"]["next_token"],
            "backlog-next"
        );
        assert_eq!(data["complete"], false);
        if matching {
            assert_eq!(searches, [Some(token.to_owned())]);
            assert_eq!(data["checkpoint"]["fresh_head"]["reused"], true);
            assert_eq!(data["checkpoint"]["fresh_head"]["prior_accepted_count"], 2);
            assert_eq!(output.accepted_reads, [2]);
        } else {
            assert_eq!(searches, [None, Some(token.to_owned())]);
            assert_eq!(data["checkpoint"]["fresh_head"]["status"], "failed");
            assert_eq!(data["failures"][0]["stage"], "head");
            assert_eq!(output.accepted_reads, [3]);
        }
    }
}

#[tokio::test]
async fn every_saved_shard_is_validated_before_search_and_failed_shards_keep_their_cursor() {
    let handles: Vec<_> = (0..36).map(|index| format!("u{index:014}")).collect();
    let mut options = fixture();
    options["authorHandles"] = json!(handles);
    let collected = AuthorCollection::parse(&options, BUDGET)
        .unwrap()
        .collect_with(
            &clock(),
            deadline(),
            &CancellationToken::new(),
            async |plan| match plan {
                ReadPlan::AccountMe(_) => owner(),
                ReadPlan::RecentSearch(_) => page("101", Some("opaque"), CREATED),
                ReadPlan::PostLookup(_) | ReadPlan::FollowingTimeline(_) => {
                    panic!("unrelated read")
                }
            },
        )
        .await
        .unwrap()
        .payload;
    let checkpoint = collected["checkpoint"].clone();
    assert_eq!(
        checkpoint["author_shards"]["0"]["pending_scan"]["next_token"], "opaque",
        "{collected}"
    );
    assert_eq!(
        checkpoint["author_shards"]["1"]["pending_scan"]["next_token"], "opaque",
        "{collected}"
    );
    assert_eq!(checkpoint["author_shards"].as_object().unwrap().len(), 2);
    options["previous"] = checkpoint.clone();
    options["previous"]["author_shards"]["1"]["pending_scan"]["page_size"] = json!(0);
    let mut calls = 0;
    let result = AuthorCollection::parse(&options, BUDGET)
        .unwrap()
        .collect_with(
            &clock(),
            deadline(),
            &CancellationToken::new(),
            async |plan| {
                calls += 1;
                assert!(matches!(plan, ReadPlan::AccountMe(_)));
                owner()
            },
        )
        .await;
    assert!(matches!(result, Err(CollectError::Invalid)));
    assert_eq!(calls, 1);
    options["previous"] = checkpoint;
    let mut searched = Vec::new();
    let output = AuthorCollection::parse(&options, BUDGET)
        .unwrap()
        .collect_with(
            &clock(),
            deadline(),
            &CancellationToken::new(),
            async |plan| match plan {
                ReadPlan::AccountMe(_) => owner(),
                ReadPlan::RecentSearch(plan) => {
                    let args = plan.request.query_parameters();
                    assert!(
                        args.iter()
                            .any(|pair| pair.0 == "next_token" && pair.1 == "opaque")
                    );
                    searched.push(args[0].1.to_string());
                    if searched.len() == 1 {
                        Err(RecentSearchError::Transport).into()
                    } else {
                        page("102", None, CREATED)
                    }
                }
                ReadPlan::PostLookup(_) | ReadPlan::FollowingTimeline(_) => {
                    panic!("unrelated read")
                }
            },
        )
        .await
        .unwrap()
        .payload;
    assert_eq!(searched.len(), 2);
    assert_ne!(searched[0], searched[1]);
    assert_eq!(
        output["checkpoint"]["author_shards"]["0"]["pending_scan"]["next_token"],
        "opaque"
    );
    assert_eq!(output["checkpoint"]["coverage"]["start"], START);
    assert_eq!(output["checkpoint"]["coverage"]["end"], END);
    assert_eq!(output["posts"][0]["id"], "102");
    assert_eq!(output["complete"], false);
}

#[tokio::test]
async fn cold_and_warm_author_cache_never_issue_a_supplemental_provider_lookup() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/2/users/me"))
        .respond_with(ResponseTemplate::new(200).set_body_json(
            json!({"data":{"id":"7","username":"fixture_owner","name":"Fixture Owner"}}),
        ))
        .expect(2)
        .mount(&server)
        .await;
    let executor = ReadExecutor::with_client(
        ApiOrigin::X,
        Arc::new(Loopback {
            origin: server.uri(),
            client: HttpxClient::default(),
        }),
    );
    let state = tempfile::tempdir().unwrap();
    let root = state.path().canonicalize().unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let token = Secret::new("synthetic-collection-credential".to_owned());
    let cancel = CancellationToken::new();
    let clock = clock();
    let mut options = fixture();
    options.as_object_mut().unwrap().remove("select");
    for cold in [true, false] {
        let mut response = json!({
            "data":[{"id":"901","text":"fixture","created_at":CREATED,"author_id":"71"}],
            "meta":{"result_count":1}
        });
        if cold {
            response["includes"] =
                json!({"users":[{"id":"71","username":"fixture_amber","name":"Fixture Amber"}]});
        }
        let route = Mock::given(method("GET"))
            .and(path("/2/tweets/search/recent"))
            .and(query_param(
                "query",
                "from:fixture_amber OR from:fixture_cobalt",
            ))
            .respond_with(ResponseTemplate::new(200).set_body_json(response))
            .expect(1)
            .mount_as_scoped(&server)
            .await;
        let mut pending = None;
        let output = AuthorCollection::parse(&options, BUDGET)
            .unwrap()
            .collect_with(&clock, deadline(), &cancel, async |plan| {
                let deferred =
                    execute_cached_read_deferred(&root, &executor, &plan, &token, &cancel, &clock)
                        .await;
                if deferred.pending_write.is_some() {
                    pending = deferred.pending_write;
                }
                deferred.report
            })
            .await
            .unwrap();
        assert_eq!(output.payload["posts"][0]["id"], "901");
        assert_eq!(
            output.payload["posts"][0]["author"]["username"],
            "fixture_amber"
        );
        assert_eq!(output.accepted_reads, [2]);
        if cold {
            assert_eq!(pending.take().unwrap().finish().await.as_str(), "ok");
        }
        drop(route);
    }
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 4);
    assert!(
        requests
            .iter()
            .all(|request| request.url.path() != "/2/users")
    );
}

#[tokio::test]
async fn malformed_provider_search_cannot_turn_a_saved_cursor_into_a_terminal_page() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/2/users/me"))
        .respond_with(ResponseTemplate::new(200).set_body_json(
            json!({"data":{"id":"7","username":"fixture_owner","name":"Fixture Owner"}}),
        ))
        .expect(3)
        .mount(&server)
        .await;
    let executor = ReadExecutor::with_client(
        ApiOrigin::X,
        Arc::new(Loopback {
            origin: server.uri(),
            client: HttpxClient::default(),
        }),
    );
    let mut options = fixture();
    options["previous"] = prior("from:fixture_amber OR from:fixture_cobalt", "saved-opaque");
    let token = Secret::new("synthetic-collection-credential".to_owned());
    let cancel = CancellationToken::new();
    for (response, malformed) in [
        (json!({}), true),
        (
            json!({"data":[],"meta":{"result_count":0,"next_token":false}}),
            true,
        ),
        (json!({"meta":{"result_count":0}}), false),
    ] {
        let mock = Mock::given(method("GET"))
            .and(path("/2/tweets/search/recent"))
            .and(query_param("next_token", "saved-opaque"))
            .respond_with(ResponseTemplate::new(200).set_body_json(response))
            .expect(1)
            .mount_as_scoped(&server)
            .await;
        let output = AuthorCollection::parse(&options, BUDGET)
            .unwrap()
            .collect_with(&clock(), deadline(), &cancel, async |plan| {
                executor
                    .execute_read_bearer_with_diagnostics(&plan, &token, &cancel)
                    .await
            })
            .await
            .unwrap();
        assert_eq!(output.payload["complete"], !malformed);
        if malformed {
            assert_eq!(
                output.payload["checkpoint"]["pending_scan"]["next_token"],
                "saved-opaque"
            );
            assert_eq!(
                output.payload["failures"][0]["diagnostics"]["code"],
                "UPSTREAM_FAILURE"
            );
            assert!(output.accepted_reads.is_empty());
        } else {
            assert!(output.payload["checkpoint"].get("pending_scan").is_none());
            assert_eq!(output.accepted_reads, [2]);
        }
        drop(mock);
    }
    assert_eq!(server.received_requests().await.unwrap().len(), 6);
}

#[tokio::test]
async fn end_lag_waits_against_the_original_deadline_before_sending_search() {
    use noko_clock::Clock;
    use std::sync::Mutex;

    struct RecordingClock {
        now: InstantUtc,
        waits: Mutex<Vec<Duration>>,
    }

    impl Clock for RecordingClock {
        fn now(&self) -> InstantUtc {
            self.now
        }

        fn sleep(&self, delay: Duration) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
            Box::pin(async move {
                self.waits.lock().unwrap().push(delay);
            })
        }

        fn sleep_until(
            &self,
            _deadline: InstantUtc,
        ) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
            panic!("unexpected wall-clock absolute sleep")
        }
    }

    let clock = RecordingClock {
        now: "2026-10-22T01:00:02Z".parse().unwrap(),
        waits: Mutex::new(Vec::new()),
    };
    for (budget, should_search) in [
        (Duration::from_secs(5), false),
        (Duration::from_secs(30), true),
    ] {
        let mut searches = 0;
        let output = AuthorCollection::parse(&fixture(), BUDGET)
            .unwrap()
            .collect_with(
                &clock,
                Instant::now() + budget,
                &CancellationToken::new(),
                async |plan| match plan {
                    ReadPlan::AccountMe(_) => owner(),
                    ReadPlan::RecentSearch(_) => {
                        assert_eq!(*clock.waits.lock().unwrap(), [Duration::from_secs(9)]);
                        searches += 1;
                        page("101", None, CREATED)
                    }
                    ReadPlan::PostLookup(_) | ReadPlan::FollowingTimeline(_) => {
                        panic!("unrelated read")
                    }
                },
            )
            .await
            .unwrap();
        assert_eq!(searches == 1, should_search);
        assert_eq!(output.payload["complete"], should_search);
    }
}

#[tokio::test]
async fn entirely_sampled_scope_has_no_regular_cursor_and_emits_draw_metadata() {
    let mut options = fixture();
    options["authorSampling"] = json!({"fixture_amber":1.0,"fixture_cobalt":0.0});
    let mut searches = 0;
    let output = AuthorCollection::parse(&options, BUDGET)
        .unwrap()
        .collect_with(
            &clock(),
            deadline(),
            &CancellationToken::new(),
            async |plan| match plan {
                ReadPlan::AccountMe(_) => owner(),
                ReadPlan::RecentSearch(plan) => {
                    assert_eq!(plan.request.query_parameters()[0].1, "from:fixture_amber");
                    searches += 1;
                    page("101", Some("sample-truncated"), CREATED)
                }
                ReadPlan::PostLookup(_) | ReadPlan::FollowingTimeline(_) => {
                    panic!("unrelated read")
                }
            },
        )
        .await
        .unwrap();
    assert_eq!(searches, 1);
    let payload = output.payload;
    assert_eq!(payload["sampling"]["day"], "2026-10-22");
    assert_eq!(payload["sampling"]["handles"][0]["status"], "drawn");
    assert_eq!(payload["sampling"]["handles"][0]["truncated"], true);
    assert_eq!(payload["sampling"]["handles"][1]["status"], "skipped");
    assert_eq!(payload["checkpoint"]["author_query"], "");
    assert!(payload["checkpoint"].get("pending_scan").is_none());
    assert_eq!(payload["complete"], true);
    assert_eq!(output.accepted_reads, [2]);
}
