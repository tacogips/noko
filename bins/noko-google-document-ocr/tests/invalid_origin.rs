#![cfg(feature = "loopback-test")]
#![forbid(unsafe_code)]

use std::process::Command;

#[test]
fn mock_origin_rejects_untrusted_urls_before_dispatch() {
    let home = tempfile::tempdir().unwrap();
    for origin in [
        "http://example.invalid:1234/",
        "http://@127.0.0.1:1234/",
        "http://127.0.0.1:1234/?x=1",
        "http://127.0.0.1:1234/#fragment",
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-document-ocr"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .env("NOKO_GOCR_TEST_LOOPBACK", origin)
            .env("NOKO_GOOGLE_DOCUMENT_OCR_ACCESS_TOKEN", "synthetic-token")
            .args([
                "reader",
                "projects.locations.processors.list",
                "--param",
                "parent=projects/fixture/locations/us",
            ])
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{origin}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("Invalid loopback origin"),
            "{origin}: {output:?}"
        );
    }
}
