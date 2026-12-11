use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};
const MODULE: &str = "Plugins.SocialWebApple.XFollowingTimeline";
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: MODULE,
        function: "plannedRequests",
        kind: AdapterKind::Relational {
            call: planned_requests,
            relation: planned_relation,
            why: "Synthetic symbolic IDs are mapped to valid numeric provider IDs; the production planner rejects bounds outside 1..=100, while the model clamps them.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "finalPage",
        kind: AdapterKind::Relational {
            call: final_page,
            relation: observed_relation,
            why: "Synthetic identifiers are mapped to valid provider IDs; a provider failure represents an incomplete aggregate.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "resolveAuthor",
        kind: AdapterKind::Relational {
            call: resolve_author,
            relation: observed_relation,
            why: "Primary and cache authors use synthetic valid profiles, projected back to their model identifiers.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "authorDelta",
        kind: AdapterKind::Relational {
            call: author_delta,
            relation: observed_relation,
            why: "The observed memory delta contains new primary profiles for retained posts; fixtures use distinct authors and an empty cache.",
        },
    },
];

struct Loopback {
    origin: String,
    http: noko_httpx::HttpxClient,
}

impl noko_httpx::HttpDoer for Loopback {
    fn execute<'a>(
        &'a self,
        mut request: http::Request<bytes::Bytes>,
        cancel: &'a tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<http::Response<hyper::body::Incoming>, noko_httpx::HttpxError>,
                > + Send
                + 'a,
        >,
    > {
        let target = request.uri().path_and_query().map(ToString::to_string);
        Box::pin(async move {
            let target = target.expect("planned provider request has a path");
            *request.uri_mut() = format!("{}{target}", self.origin)
                .parse()
                .expect("valid loopback URI");
            self.http.execute(request, cancel).await
        })
    }
}

fn planned_requests(input: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_x_read::sdk_reader::plan_read;
    let account = input["account"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("account".into()))?;
    let users: Vec<String> = serde_json::from_value(input["users"].clone())
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let maximum = input["maxUsers"]
        .as_str()
        .and_then(|v| v.parse::<u64>().ok())
        .ok_or_else(|| AdapterError::Decode("maxUsers".into()))?;
    let budget = std::time::Duration::from_secs(4);
    let config = json!({"operation":"followingTimeline","arguments":{"maxUsers":maximum,"maxResultsPerUser":5},"providerFailure":"fail"});
    let plan = match plan_read(&config, budget, budget) {
        Ok(Some(plan)) => plan.plan,
        Err("invalid followingTimeline bound") if !(1..=100).contains(&maximum) => {
            return Ok(json!({"rejected":true}));
        }
        _ => return Err(AdapterError::Rust("planning following timeline".into())),
    };
    let unique: std::collections::HashSet<_> = users.iter().collect();
    if unique.len() != users.len() || users.len() > 100 {
        return Err(AdapterError::Domain(
            "fixture requires distinct bounded users".into(),
        ));
    }
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    runtime.block_on(async {
        use noko_plugin_x_core::env::Secret;
        use noko_plugin_x_read::recent_search::execute::{
            ApiOrigin, ReadExecutor, ReadOutcome, ReadPage,
        };
        use wiremock::{
            Mock, MockServer, ResponseTemplate,
            matchers::{method, path},
        };
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/2/users/me"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"data":{"id":"50"}})))
            .mount(&server)
            .await;
        let provider_users: Vec<_> = users
            .iter()
            .enumerate()
            .map(|(i, _)| json!({"id":(1000+i).to_string()}))
            .collect();
        Mock::given(method("GET"))
            .and(path("/2/users/50/following"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"data":provider_users})))
            .mount(&server)
            .await;
        for (i, _) in users.iter().enumerate() {
            Mock::given(method("GET"))
                .and(path(format!("/2/users/{}/tweets", 1000 + i)))
                .respond_with(
                    ResponseTemplate::new(200).set_body_json(json!({"meta":{"result_count":0}})),
                )
                .mount(&server)
                .await;
        }
        let executor = ReadExecutor::with_client(
            ApiOrigin::X,
            std::sync::Arc::new(Loopback {
                origin: server.uri(),
                http: noko_httpx::HttpxClient::default(),
            }),
        );
        let result = executor
            .execute_read_bearer_with_diagnostics(
                &plan,
                &Secret::new("synthetic".into()),
                &tokio_util::sync::CancellationToken::new(),
            )
            .await;
        if !matches!(
            result.result,
            Ok(ReadOutcome::Page(ReadPage::FollowingTimeline(_)))
        ) {
            return Err(AdapterError::Rust(
                "synthetic timeline did not complete".into(),
            ));
        }
        let requests = server
            .received_requests()
            .await
            .ok_or_else(|| AdapterError::Rust("missing request trace".into()))?;
        let mut trace = Vec::new();
        for request in requests {
            let path = request.url.path();
            if path == "/2/users/me" {
                trace.push(json!({"kind":"accountMe","fields":{}}));
            } else if path == "/2/users/50/following" {
                trace.push(json!({"kind":"following","fields":{"account":account}}));
            } else {
                let index = path
                    .strip_prefix("/2/users/")
                    .and_then(|s| s.strip_suffix("/tweets"))
                    .and_then(|s| s.parse::<usize>().ok())
                    .and_then(|n| n.checked_sub(1000))
                    .ok_or_else(|| AdapterError::Rust("unexpected request path".into()))?;
                let user = users
                    .get(index)
                    .ok_or_else(|| AdapterError::Rust("unexpected user".into()))?;
                trace.push(json!({"kind":"tweets","fields":{"user":user}}));
            }
        }
        Ok(json!({"trace":trace}))
    })
}

fn planned_relation(input: &Value, actual: &Value, expected: &Value) -> bool {
    let maximum = input["maxUsers"]
        .as_str()
        .and_then(|v| v.parse::<u64>().ok());
    if maximum.is_some_and(|n| !(1..=100).contains(&n)) {
        actual["rejected"] == true
    } else {
        actual.get("trace") == Some(expected)
    }
}

fn strings(input: &Value, key: &str) -> Result<Vec<String>, AdapterError> {
    serde_json::from_value(input[key].clone()).map_err(|e| AdapterError::Decode(e.to_string()))
}

fn optional(input: &Value, key: &str) -> Result<Option<String>, AdapterError> {
    serde_json::from_value(input[key].clone()).map_err(|e| AdapterError::Decode(e.to_string()))
}

fn observed_relation(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual.get("observed") == Some(expected)
}

fn final_page(input: &Value) -> Result<Value, AdapterError> {
    let rows = strings(input, "rows")?;
    let completed = input["completed"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("completed".into()))?;
    let maximum = input["maxResults"]
        .as_str()
        .and_then(|v| v.parse::<usize>().ok())
        .ok_or_else(|| AdapterError::Decode("maxResults".into()))?;
    let result = execute_fixture(&rows, &[], &[], maximum, completed)?;
    Ok(json!({"observed": result.page}))
}

fn resolve_author(input: &Value) -> Result<Value, AdapterError> {
    let author = input["authorId"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("authorId".into()))?
        .to_owned();
    let primary = optional(input, "primary")?.into_iter().collect::<Vec<_>>();
    let cached = optional(input, "cached")?.into_iter().collect::<Vec<_>>();
    let result = execute_fixture(std::slice::from_ref(&author), &primary, &cached, 1, true)?;
    Ok(json!({"observed":result.authors.first().cloned().flatten()}))
}

fn author_delta(input: &Value) -> Result<Value, AdapterError> {
    let retained = strings(input, "retainedAuthors")?;
    let primary = strings(input, "primaryAuthors")?;
    let completed = input["completed"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("completed".into()))?;
    let result = execute_fixture(&retained, &primary, &[], 5, completed)?;
    Ok(json!({"observed":result.delta}))
}

struct FixtureObservation {
    page: Option<Vec<String>>,
    authors: Vec<Option<String>>,
    delta: Vec<String>,
}

fn execute_fixture(
    rows: &[String],
    primary: &[String],
    cached: &[String],
    maximum: usize,
    completed: bool,
) -> Result<FixtureObservation, AdapterError> {
    use noko_plugin_x_read::sdk_reader::plan_read;
    if rows.len() > 5 || primary.len() > 100 || !(1..=100).contains(&maximum) {
        return Err(AdapterError::Domain("fixture bounds".into()));
    }
    let all: std::collections::BTreeSet<_> =
        rows.iter().chain(primary).chain(cached).cloned().collect();
    let identifiers: std::collections::BTreeMap<_, _> = all
        .into_iter()
        .enumerate()
        .map(|(i, name)| (name, (1000 + i).to_string()))
        .collect();
    let reverse: std::collections::BTreeMap<_, _> = identifiers
        .iter()
        .map(|(k, v)| (v.clone(), k.clone()))
        .collect();
    let posts: Vec<Value> = rows.iter().enumerate().map(|(i, author)| json!({"id": (5000+i).to_string(), "text":"synthetic", "author_id":identifiers[author]})).collect();
    let profiles = |names: &[String]| {
        names
            .iter()
            .map(|name| json!({"id":identifiers[name], "username":"fixture"}))
            .collect::<Vec<_>>()
    };
    let primary_profiles = profiles(primary);
    let cache_profiles = profiles(cached);
    let budget = std::time::Duration::from_secs(4);
    let config = json!({"operation":"followingTimeline","arguments":{"maxResults":maximum,"maxUsers":1,"maxResultsPerUser":5},"providerFailure":"fail"});
    let plan = plan_read(&config, budget, budget)
        .map_err(|e| AdapterError::Rust(e.into()))?
        .ok_or_else(|| AdapterError::Rust("missing plan".into()))?
        .plan;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    runtime.block_on(async {
        use noko_plugin_x_core::{env::Secret, memory::UserMemory};
        use noko_plugin_x_read::recent_search::execute::{
            ApiOrigin, ReadExecutor, ReadOutcome, ReadPage,
        };
        use wiremock::{
            Mock, MockServer, ResponseTemplate,
            matchers::{method, path},
        };
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/2/users/me"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"data":{"id":"50"}})))
            .mount(&server)
            .await;
        Mock::given(method("GET"))
            .and(path("/2/users/50/following"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"data":[{"id":"60"}]})))
            .mount(&server)
            .await;
        let response = if completed {
            ResponseTemplate::new(200)
                .set_body_json(json!({"data":posts,"includes":{"users":primary_profiles}}))
        } else {
            ResponseTemplate::new(503)
        };
        Mock::given(method("GET"))
            .and(path("/2/users/60/tweets"))
            .respond_with(response)
            .mount(&server)
            .await;
        let executor = ReadExecutor::with_client(
            ApiOrigin::X,
            std::sync::Arc::new(Loopback {
                origin: server.uri(),
                http: noko_httpx::HttpxClient::default(),
            }),
        );
        let mut memory = UserMemory::from_json(&json!(cache_profiles).to_string())
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        let report = executor
            .execute_read_bearer_with_user_memory(
                &plan,
                &Secret::new("synthetic".into()),
                &tokio_util::sync::CancellationToken::new(),
                &mut memory,
            )
            .await;
        let delta = report
            .user_memory
            .map(|v| {
                v.delta
                    .iter()
                    .filter_map(|author| reverse.get(author.id()).cloned())
                    .collect()
            })
            .unwrap_or_default();
        let (page, authors) = match report.result {
            Ok(ReadOutcome::Page(ReadPage::FollowingTimeline(page))) => {
                let mut out = Vec::new();
                let mut authors = Vec::new();
                for post in page.posts {
                    let index = post["id"]
                        .as_str()
                        .and_then(|v| v.parse::<usize>().ok())
                        .and_then(|v| v.checked_sub(5000))
                        .ok_or_else(|| AdapterError::Rust("invalid post id".into()))?;
                    out.push(
                        rows.get(index)
                            .ok_or_else(|| AdapterError::Rust("unknown post id".into()))?
                            .clone(),
                    );
                    authors.push(
                        post.pointer("/author/id")
                            .and_then(Value::as_str)
                            .and_then(|v| reverse.get(v))
                            .cloned(),
                    );
                }
                (Some(out), authors)
            }
            Err(noko_plugin_x_read::recent_search::execute::RecentSearchError::ProviderStatus(
                code,
            )) if !completed && code == http::StatusCode::SERVICE_UNAVAILABLE => (None, Vec::new()),
            Ok(ReadOutcome::ProviderFailure(code))
                if !completed && code == http::StatusCode::SERVICE_UNAVAILABLE =>
            {
                (None, Vec::new())
            }
            _ => return Err(AdapterError::Rust("timeline fixture failed".into())),
        };
        Ok(FixtureObservation {
            page,
            authors,
            delta,
        })
    })
}
