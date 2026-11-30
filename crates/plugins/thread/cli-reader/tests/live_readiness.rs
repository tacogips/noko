//! Opt-in, read-only readiness check against the canonical Threads API.

use noko_tool_kit::EnvMap;

// Run only with `kinko exec` injecting the dedicated credential and exact opt-in.
#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_THREAD=1 and a dedicated Threads test profile access token"]
async fn live_me_read_only_smoke() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_THREAD").as_deref() == Ok("1"),
        "live Threads CLI test requires NOKO_TEST_LIVE_THREAD=1"
    );
    let token = std::env::var("NOKO_TEST_THREAD_ACCESS_TOKEN")
        .unwrap_or_else(|_| panic!("dedicated live Threads credential must be injected by kinko"));
    assert!(!token.is_empty());
    let mut env = EnvMap::new();
    env.insert("THREADS_ACCESS_TOKEN".into(), token);
    let args = ["me", "--fields", "id"].map(str::to_owned);
    let result = noko_plugin_thread_cli_reader::run(&args, &env).await;
    assert!(result.is_ok(), "live Threads request failed");
    let value: serde_json::Value =
        serde_json::from_str(&result.unwrap()).expect("live Threads response must be JSON");
    assert!(
        value
            .get("id")
            .and_then(serde_json::Value::as_str)
            .is_some_and(|id| !id.is_empty())
    );
}
