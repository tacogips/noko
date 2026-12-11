#![cfg(feature = "loopback-test")]
#![forbid(unsafe_code)]

use std::process::Command;

#[test]
fn unsafe_loopback_origin_is_rejected_before_dispatch() {
    let home = tempfile::tempdir().unwrap();
    for origin in [
        "http://example.invalid:1234",
        "http://user@127.0.0.1:1234",
        "http://127.0.0.1:1234?x=1",
        "http://127.0.0.1:1234#fragment",
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-sheet-writer"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .env("NOKO_GDOCS_TEST_LOOPBACK", origin)
            .args(["fixture", "fixture"])
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{origin}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stdout)
                .contains("VALIDATION_ERROR: invalid Google Documents loopback URL"),
            "{origin}: {output:?}"
        );
    }
}
