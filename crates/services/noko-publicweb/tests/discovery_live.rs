use noko_publicweb::discovery::{DiscoveryQuery, discovery_exa};
use std::time::Duration;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

fn enabled(value: Option<&str>) -> bool {
    value == Some("1")
}

#[test]
fn live_opt_in_requires_exact_value() {
    for value in [
        None,
        Some(""),
        Some("0"),
        Some("true"),
        Some(" 1"),
        Some("1 "),
        Some("01"),
    ] {
        assert!(!enabled(value));
    }
    assert!(enabled(Some("1")));
}

#[tokio::test]
#[ignore = "requires explicit provider opt-in and a dedicated fixture credential"]
async fn live_publicweb_exa_discovery() {
    assert!(
        enabled(
            std::env::var("NOKO_TEST_LIVE_PUBLICWEB_EXA")
                .ok()
                .as_deref()
        ),
        "set NOKO_TEST_LIVE_PUBLICWEB_EXA=1 to run this smoke"
    );
    let token = Zeroizing::new(
        std::env::var("NOKO_TEST_PUBLICWEB_EXA_API_KEY")
            .unwrap_or_else(|_| panic!("set the dedicated PublicWeb Exa fixture credential")),
    );
    let result = discovery_exa(
        token,
        DiscoveryQuery {
            query: "Rust programming language official documentation".into(),
            max_results: 2,
            timeout: Duration::from_secs(25),
            cancellation: CancellationToken::new(),
        },
    )
    .await;
    assert!(result.is_ok(), "PublicWeb Exa discovery smoke failed");
    assert!(
        result.unwrap().urls.len() <= 2,
        "result count exceeded limit"
    );
}

#[cfg(unix)]
#[test]
fn malformed_fixture_credential_is_not_reported() {
    use std::os::unix::ffi::OsStringExt;

    let marker = "invented-credential-marker";
    let mut bytes = marker.as_bytes().to_vec();
    bytes.push(0xff);
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--ignored", "--exact", "live_publicweb_exa_discovery"])
        .env_clear()
        .env("NOKO_TEST_LIVE_PUBLICWEB_EXA", "1")
        .env(
            "NOKO_TEST_PUBLICWEB_EXA_API_KEY",
            std::ffi::OsString::from_vec(bytes),
        )
        .output()
        .unwrap();
    assert!(!output.status.success());
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stdout.contains("set the dedicated PublicWeb Exa fixture credential")
            || stderr.contains("set the dedicated PublicWeb Exa fixture credential")
    );
    assert!(!stdout.contains(marker));
    assert!(!stderr.contains(marker));
}
