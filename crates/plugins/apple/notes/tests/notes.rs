use noko_plugin_apple_config::AppleConfig;
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_notes::{Notes, templates as t};
use noko_plugin_apple_osa::{OsaError, OsaRunner, WRITE_MARKER};
use std::{
    future::Future,
    pin::Pin,
    sync::atomic::{AtomicUsize, Ordering},
};

struct Fake {
    calls: AtomicUsize,
    marker: bool,
}
impl OsaRunner for Fake {
    fn run<'a>(
        &'a self,
        _: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<String, OsaError>> + Send + 'a>> {
        Box::pin(async move {
            let n = self.calls.fetch_add(1, Ordering::SeqCst);
            if n == 0 {
                Err(OsaError::Failed {
                    exit_code: 1,
                    stdout: Vec::new(),
                    stderr: format!("{} -600", if self.marker { WRITE_MARKER } else { "" })
                        .into_bytes(),
                    signaled: false,
                })
            } else {
                Ok("ok".into())
            }
        })
    }
}
fn config() -> AppleConfig {
    let mut config = AppleConfig::default();
    config.write_retry.initial_delay_secs = 0;
    config.write_retry.max_retries = 1;
    config
}
#[test]
fn builders_encode_user_inputs() {
    let input = "quote\" slash\\ newline\n";
    let literal = serde_json::to_string(input).unwrap();
    let reads = [
        t::accounts(),
        t::folders(input),
        t::hydrate_metadata(input),
        t::note_get(input),
        t::body_search(input),
        t::attachment_export(input, input),
    ];
    let writes = [
        t::create_folder(input, input),
        t::replace_folder(input, input),
        t::move_folder(input, input),
        t::delete_folder(input),
        t::create_note(input, input, input),
        t::replace_note(input, input),
        t::move_note(input, input),
        t::delete_note(input),
        t::add_attachment(input, input),
        t::delete_attachment(input),
    ];
    assert_eq!(reads.len() + writes.len(), 16);
    for script in reads
        .iter()
        .skip(1)
        .map(|s| s.as_str())
        .chain(writes.iter().map(|s| s.as_str()))
    {
        assert!(script.contains(&literal));
        assert!(!script.contains(input));
    }
    for script in &writes {
        assert_eq!(
            script.as_str().matches("appleGatewayWillWrite();").count(),
            1
        );
        assert_eq!(
            script
                .as_str()
                .matches("function appleGatewayWillWrite()")
                .count(),
            1
        );
    }
}
#[test]
fn metadata_hydration_uses_bulk_collection_getters() {
    let script = t::hydrate_metadata("folder");
    let script = script.as_str();
    for getter in [
        "const ns = folder.notes",
        "ns.id()",
        "ns.name()",
        "ns.modificationDate()",
        "ids.map(",
    ] {
        assert!(script.contains(getter));
    }
    assert!(!script.contains("folder.notes().map"));
}
#[tokio::test]
async fn write_retry_respects_marker() {
    for marker in [false, true] {
        let runner = Fake {
            calls: AtomicUsize::new(0),
            marker,
        };
        let config = config();
        let result = Notes {
            config: &config,
            runner: &runner,
        }
        .write(&t::delete_note("id"))
        .await;
        if marker {
            let AppleError::Coded { details, .. } = result.unwrap_err() else {
                panic!("expected coded error")
            };
            assert_eq!(
                details.get("writeOutcome").map(String::as_str),
                Some("unknown")
            );
            assert_eq!(runner.calls.load(Ordering::SeqCst), 1);
        } else {
            assert_eq!(result.unwrap(), "ok");
            assert_eq!(runner.calls.load(Ordering::SeqCst), 2);
        }
    }
}
#[tokio::test]
async fn disabled_and_attachment_cache() {
    let runner = Fake {
        calls: AtomicUsize::new(0),
        marker: false,
    };
    let mut config = config();
    config.domains.notes = false;
    let notes = Notes {
        config: &config,
        runner: &runner,
    };
    assert_eq!(
        notes.read(&t::accounts()).await.unwrap_err().code(),
        ErrorCode::DomainDisabled
    );
    assert_eq!(
        notes.write(&t::delete_note("id")).await.unwrap_err().code(),
        ErrorCode::DomainDisabled
    );
    assert_eq!(runner.calls.load(Ordering::SeqCst), 0);
    let dir = tempfile::tempdir().unwrap();
    config.domains.notes = true;
    config.storage.cache_dir = dir.path().to_path_buf();
    Notes {
        config: &config,
        runner: &runner,
    }
    .materialize_attachment("file", b"bytes")
    .unwrap();
    assert_eq!(std::fs::read(dir.path().join("file")).unwrap(), b"bytes");
}
