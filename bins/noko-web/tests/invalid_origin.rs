#![forbid(unsafe_code)]

use std::process::Command;

#[test]
fn hosted_environment_origins_reject_unsafe_urls() {
    let home = tempfile::tempdir().unwrap();
    let database = home
        .path()
        .canonicalize()
        .unwrap()
        .join("strategies.sqlite3");
    let source = "https://example.invalid/feed";
    let mut store = noko_plugin_web_store::StrategyStore::open(&database).unwrap();
    store
        .save(
            source,
            r#"{"kind":"rss","feed_url":"https://example.invalid/feed"}"#,
        )
        .unwrap();
    drop(store);
    for (backend, base, key) in [
        ("firecrawl", "FIRECRAWL_BASE_URL", "FIRECRAWL_API_KEY"),
        ("zenrows", "ZENROWS_BASE_URL", "ZENROWS_API_KEY"),
        ("kitesurf", "KITESURF_BASE_URL", "KITESURF_API_KEY"),
    ] {
        for origin in [
            "http://localhost",
            "http://example.invalid",
            "https://user@example.invalid",
            "https://@example.invalid",
            "https://example.invalid?x=1",
            "https://example.invalid#x",
        ] {
            let output = Command::new(env!("CARGO_BIN_EXE_noko-web"))
                .env_clear()
                .env("HOME", home.path())
                .env("NOKO_STATE_DIR", home.path().join("state"))
                .env("WEB_GATEWAY_DB", &database)
                .env(base, origin)
                .env(key, "synthetic-key")
                .env("KITESURF_ACCOUNT_ID", "synthetic-account")
                .args(["fetch", source, "--backend", backend])
                .output()
                .unwrap();
            assert_eq!(
                output.status.code(),
                Some(2),
                "{backend} {origin}: {output:?}"
            );
            assert!(
                String::from_utf8_lossy(&output.stderr).contains("invalid hosted scraper request"),
                "{backend} {origin}: {output:?}"
            );
        }
        // Both schemes pass origin validation. The independent public-network guard
        // then refuses to send these loopback requests in production CLI mode.
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        for scheme in ["http", "https"] {
            let origin = format!("{scheme}://{}", listener.local_addr().unwrap());
            let output = Command::new(env!("CARGO_BIN_EXE_noko-web"))
                .env_clear()
                .env("HOME", home.path())
                .env("NOKO_STATE_DIR", home.path().join("state"))
                .env("WEB_GATEWAY_DB", &database)
                .env(base, origin)
                .env(key, "synthetic-key")
                .env("KITESURF_ACCOUNT_ID", "synthetic-account")
                .args(["fetch", source, "--backend", backend])
                .output()
                .unwrap();
            assert_eq!(output.status.code(), Some(2), "{backend}: {output:?}");
            let stderr = String::from_utf8_lossy(&output.stderr);
            assert!(
                stderr.contains("hosted scrape failed"),
                "{backend}: {stderr}"
            );
            assert!(!stderr.contains("invalid hosted scraper request"));
            assert_eq!(
                listener.accept().unwrap_err().kind(),
                std::io::ErrorKind::WouldBlock
            );
        }
    }
}

#[test]
fn llm_configuration_rejects_unsafe_provider_endpoints_before_dispatch() {
    let home = tempfile::tempdir().unwrap();
    let database = home
        .path()
        .canonicalize()
        .unwrap()
        .join("strategies.sqlite3");
    let config = home.path().join("config.json");
    let source = "https://example.invalid/feed";
    let mut store = noko_plugin_web_store::StrategyStore::open(&database).unwrap();
    store
        .save(
            source,
            r#"{"kind":"llm","url":"https://example.invalid/feed"}"#,
        )
        .unwrap();
    drop(store);
    for endpoint in [
        "http://example.invalid",
        "https://user@example.invalid",
        "https://example.invalid?x=1",
        "https://example.invalid#fragment",
    ] {
        std::fs::write(
            &config,
            format!(r#"{{"llm":{{"mode":"http","model":"fixture","endpoint":"{endpoint}"}}}}"#),
        )
        .unwrap();
        let output = Command::new(env!("CARGO_BIN_EXE_noko-web"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .env("WEB_GATEWAY_DB", &database)
            .args(["fetch", source, "--config"])
            .arg(&config)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{endpoint}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("invalid LLM configuration"),
            "{endpoint}: {output:?}"
        );
    }
}
