use super::*;
use noko_clock::FakeClock;
use std::{os::unix::fs::PermissionsExt, path::Path};
use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};

fn clock() -> FakeClock {
    FakeClock::new(
        chrono::DateTime::parse_from_rfc3339("2026-01-31T12:00:00Z")
            .unwrap()
            .to_utc(),
    )
}
fn write_config(path: &Path, capability: &str, operations: &[&str]) {
    let mut profile = json!({"id":"test", "capability":capability, "apiVersion":"v1.3", "accessTokenEnvironmentVariable":"TEST_TOKEN", "advertiserIds":["123"], "operations":operations});
    if operations.contains(&"advertisers.list") {
        profile["appId"] = json!("app");
        profile["appSecretEnvironmentVariable"] = json!("TEST_SECRET");
    }
    std::fs::write(
        path,
        json!({"schemaVersion":1,"profiles":[profile]}).to_string(),
    )
    .unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).unwrap();
}
fn environment(path: &Path, credentials: bool) -> EnvMap {
    let mut env = EnvMap::new();
    env.insert(
        "NOKO_TIKTOK_BUSINESS_CONFIG".into(),
        path.to_string_lossy().into_owned(),
    );
    if credentials {
        env.insert("TEST_TOKEN".into(), "token".into());
        env.insert("TEST_SECRET".into(), "secret".into());
    }
    env
}
fn args(values: &[&str]) -> Vec<String> {
    values.iter().map(|s| (*s).to_owned()).collect()
}
fn report(start: &str, end: &str) -> String {
    json!({"advertiser_id":"123","start_date":start,"end_date":end,"data_level":"AUCTION_AD", "dimensions":["stat_time_day"],"metrics":["spend"]}).to_string()
}

#[tokio::test]
async fn report_dates_and_file_rejected_before_credentials_or_transport() {
    let dir = tempfile::tempdir().unwrap();
    let config = dir.path().join("profiles.json");
    write_config(&config, "reader", &["reports.integrated"]);
    let env = environment(&config, false);
    let clock = clock();
    let executor = TikTokExecutor::default();
    for (start, end) in [("2025-12-31", "2026-01-31"), ("2026-01-31", "2026-02-01")] {
        let request = report(start, end);
        let result = run_with_deps(
            &args(&[
                "reports.integrated",
                "--profile",
                "test",
                "--request",
                &request,
            ]),
            &env,
            &clock,
            &executor,
        )
        .await;
        assert!(
            matches!(result, Err(TikTokError::InvalidArgument(_))),
            "{result:?}"
        );
    }
    let file = dir.path().join("report.json");
    for (content, mode) in [
        (report("2026-01-01", "2026-01-31"), 0o666),
        ("x".repeat(65_537), 0o600),
        (
            "{\"advertiser_id\":\"123\",\"advertiser_id\":\"123\"}".to_owned(),
            0o600,
        ),
    ] {
        std::fs::write(&file, content).unwrap();
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(mode)).unwrap();
        let result = run_with_deps(
            &args(&[
                "reports.integrated",
                "--profile",
                "test",
                "--request-file",
                file.to_str().unwrap(),
            ]),
            &env,
            &clock,
            &executor,
        )
        .await;
        assert!(
            matches!(result, Err(TikTokError::InvalidArgument(_))),
            "{result:?}"
        );
    }
}

#[tokio::test]
async fn authorization_and_utility_commands_fail_closed() {
    let dir = tempfile::tempdir().unwrap();
    let config = dir.path().join("profiles.json");
    write_config(&config, "reader", &["campaigns.list"]);
    let env = environment(&config, false);
    let clock = clock();
    let executor = TikTokExecutor::default();
    assert!(
        run_with_deps(&args(&["catalog", "show"]), &env, &clock, &executor)
            .await
            .is_ok()
    );
    assert!(
        run_with_deps(&args(&["config", "validate"]), &env, &clock, &executor)
            .await
            .is_ok()
    );
    for input in [
        args(&["ads.list", "--profile", "test"]),
        args(&[
            "campaigns.list",
            "--profile",
            "test",
            "--advertiser-id",
            "456",
        ]),
    ] {
        assert!(matches!(
            run_with_deps(&input, &env, &clock, &executor).await,
            Err(TikTokError::UnauthorizedOperation(_))
        ));
    }
    write_config(&config, "writer", &["ads.status.update"]);
    assert!(matches!(
        run_with_deps(
            &args(&["campaigns.list", "--profile", "test"]),
            &env,
            &clock,
            &executor
        )
        .await,
        Err(TikTokError::UnauthorizedOperation(_))
    ));
    write_config(&config, "reader", &["campaigns.list"]);
    let env = environment(&config, true);
    assert!(matches!(
        run_with_deps(
            &args(&[
                "campaigns.list",
                "--profile",
                "test",
                "--advertiser-id",
                "123"
            ]),
            &env,
            &clock,
            &executor
        )
        .await,
        Err(TikTokError::InvalidConfiguration(_))
    ));
}

#[tokio::test]
async fn reader_filters_and_validates_provider_pages() {
    let dir = tempfile::tempdir().unwrap();
    let config = dir.path().join("profiles.json");
    write_config(
        &config,
        "reader",
        &["advertisers.list", "advertisers.get", "campaigns.list"],
    );
    let env = environment(&config, true);
    let clock = clock();
    let server = MockServer::start().await;
    let executor = TikTokExecutor::loopback_for_testing(&server.uri()).unwrap();
    let mock = Mock::given(method("GET")).respond_with(ResponseTemplate::new(200).set_body_json(json!({"code":0,"request_id":"1","data":{"list":[{"advertiser_id":"123"},{"advertiser_id":"456"}]}}))).mount_as_scoped(&server).await;
    let result = run_with_deps(
        &args(&["advertisers.list", "--profile", "test"]),
        &env,
        &clock,
        &executor,
    )
    .await
    .unwrap();
    assert_eq!(result["data"]["list"], json!([{"advertiser_id":"123"}]));
    drop(mock);
    let mock = Mock::given(method("GET"))
        .respond_with(ResponseTemplate::new(200).set_body_json(
            json!({"code":0,"request_id":"1","data":{"list":[{"advertiser_id":"456"}]}}),
        ))
        .mount_as_scoped(&server)
        .await;
    assert!(matches!(
        run_with_deps(
            &args(&[
                "advertisers.get",
                "--profile",
                "test",
                "--advertiser-id",
                "123"
            ]),
            &env,
            &clock,
            &executor
        )
        .await,
        Err(TikTokError::InvalidResponse(_))
    ));
    drop(mock);
    let _mock = Mock::given(method("GET")).respond_with(ResponseTemplate::new(200).set_body_json(json!({"code":0,"request_id":"1","data":{"list":[],"page_info":{"page":2,"page_size":100}}}))).mount_as_scoped(&server).await;
    assert!(matches!(
        run_with_deps(
            &args(&[
                "campaigns.list",
                "--profile",
                "test",
                "--advertiser-id",
                "123"
            ]),
            &env,
            &clock,
            &executor
        )
        .await,
        Err(TikTokError::InvalidResponse(_))
    ));
}

#[tokio::test]
async fn reader_sends_requested_page_and_rejects_inconsistent_totals() {
    use wiremock::matchers::{header, path, query_param};

    let dir = tempfile::tempdir().unwrap();
    let config = dir.path().join("profiles.json");
    write_config(&config, "reader", &["campaigns.list"]);
    let env = environment(&config, true);
    let clock = clock();
    let server = MockServer::start().await;
    let executor = TikTokExecutor::loopback_for_testing(&server.uri()).unwrap();
    let request = args(&[
        "campaigns.list",
        "--profile",
        "test",
        "--advertiser-id",
        "123",
        "--page",
        "2",
        "--page-size",
        "2",
    ]);
    for (pages, valid) in [(2, true), (3, false)] {
        server.reset().await;
        let campaign = json!({"campaign_id":"synthetic-campaign"});
        let response = json!({"code":0,"request_id":"synthetic-request","data":{
            "list":[campaign],
            "page_info":{"page":2,"page_size":2,"total_number":3,"total_page":pages}
        }});
        Mock::given(method("GET"))
            .and(path("/campaign/get/"))
            .and(query_param("advertiser_id", "123"))
            .and(query_param("page", "2"))
            .and(query_param("page_size", "2"))
            .and(header("Access-Token", "token"))
            .respond_with(ResponseTemplate::new(200).set_body_json(&response))
            .expect(1)
            .mount(&server)
            .await;
        let result = run_with_deps(&request, &env, &clock, &executor).await;
        if valid {
            assert_eq!(result.unwrap()["data"], response["data"]);
        } else {
            assert!(matches!(result, Err(TikTokError::InvalidResponse(_))));
        }
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}
