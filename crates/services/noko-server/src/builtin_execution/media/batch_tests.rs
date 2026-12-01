use super::*;
use std::sync::{Arc, Barrier};

fn setup() -> (tempfile::TempDir, std::path::PathBuf, std::path::PathBuf) {
    let temp = tempfile::tempdir().unwrap();
    let state = temp.path().join("state");
    let output = temp.path().join("output");
    std::fs::create_dir(&state).unwrap();
    std::fs::create_dir(&output).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&state, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    (
        temp,
        state.canonicalize().unwrap(),
        output.canonicalize().unwrap(),
    )
}
fn input() -> [BatchOutput<'static>; 2] {
    [
        BatchOutput {
            bytes: b"ID3 first",
            start: Some(0.0),
            end: Some(1.0),
        },
        BatchOutput {
            bytes: b"ID3 second",
            start: Some(1.0),
            end: Some(2.0),
        },
    ]
}
#[test]
fn competing_writers_reopen_and_tampering() {
    let (_temp, state, output) = setup();
    let barrier = Arc::new(Barrier::new(2));
    let threads: Vec<_> = (0..2)
        .map(|_| {
            let (state, output, barrier) = (state.clone(), output.clone(), barrier.clone());
            std::thread::spawn(move || {
                let cache = Cache::new(&state, "test".into()).unwrap();
                let root = Root::open(&output, true, None).unwrap();
                barrier.wait();
                publish_batch(
                    &cache,
                    &output,
                    &root,
                    &serde_json::json!({"route":"synthetic"}),
                    "audio-segments",
                    &input(),
                    &CancellationToken::new(),
                )
                .unwrap()
            })
        })
        .collect();
    let results: Vec<_> = threads.into_iter().map(|t| t.join().unwrap()).collect();
    assert_eq!(results[0].0, results[1].0);
    assert_ne!(results[0].2, results[1].2);
    assert_eq!(std::fs::read_dir(&output).unwrap().count(), 1);
    let cache = Cache::new(&state, "test".into()).unwrap();
    let root = Root::open(&output, true, None).unwrap();
    let id = serde_json::json!({"route":"synthetic"});
    assert_eq!(
        lookup_batch(&cache, &output, &root, &id, "audio-segments")
            .unwrap()
            .unwrap()
            .1,
        results[0].1
    );
    std::fs::write(output.join(&results[0].0).join("extra"), b"extra").unwrap();
    assert!(lookup_batch(&cache, &output, &root, &id, "audio-segments").is_err());
    std::fs::remove_file(output.join(&results[0].0).join("extra")).unwrap();
    let entry = output.join(&results[0].0).join("segment-0000.mp3");
    let alias = output.join("hardlink");
    std::fs::hard_link(&entry, &alias).unwrap();
    assert!(lookup_batch(&cache, &output, &root, &id, "audio-segments").is_err());
    std::fs::remove_file(alias).unwrap();
    let manifest = output.join(&results[0].0).join("batch.manifest");
    let original = std::fs::read(&manifest).unwrap();
    std::fs::write(&manifest, b"{}").unwrap();
    assert!(lookup_batch(&cache, &output, &root, &id, "audio-segments").is_err());
    std::fs::write(&manifest, original).unwrap();
    std::fs::write(
        output.join(&results[0].0).join("segment-0000.mp3"),
        b"ID3 altered",
    )
    .unwrap();
    assert!(lookup_batch(&cache, &output, &root, &id, "audio-segments").is_err());
}
#[test]
fn cancellation_and_malformed_references_fail_closed() {
    let (_temp, state, output) = setup();
    let cache = Cache::new(&state, "test".into()).unwrap();
    let root = Root::open(&output, true, None).unwrap();
    let id = serde_json::json!({"route":"synthetic"});
    let cancel = CancellationToken::new();
    cancel.cancel();
    assert!(
        publish_batch(
            &cache,
            &output,
            &root,
            &id,
            "audio-segments",
            &input(),
            &cancel
        )
        .is_err()
    );
    assert_eq!(std::fs::read_dir(&output).unwrap().count(), 0);
    assert!(
        lookup_batch(&cache, &output, &root, &id, "audio-segments")
            .unwrap()
            .is_none()
    );
    assert!(
        verify_batch(
            &output,
            &root,
            &fingerprint(&id),
            "audio-segments",
            "../outside",
            &"0".repeat(64),
            0
        )
        .is_err()
    );
    let bad = [BatchOutput {
        bytes: b"bad",
        start: None,
        end: None,
    }];
    assert!(
        publish_batch(
            &cache,
            &output,
            &root,
            &id,
            "audio-segments",
            &bad,
            &CancellationToken::new()
        )
        .is_err()
    );
    assert_eq!(std::fs::read_dir(&output).unwrap().count(), 0);
}

struct FailManifest;
impl noko_fsafe::FaultHooks for FailManifest {
    fn at(&self, point: noko_fsafe::FaultPoint, path: &str) -> Result<(), noko_fsafe::FsafeError> {
        if point == noko_fsafe::FaultPoint::AfterRename && path == "batch.manifest" {
            return Err(noko_fsafe::FsafeError::FaultInjected(point, path.into()));
        }
        Ok(())
    }
}
#[test]
fn post_rename_write_failure_removes_attempt() {
    let (_temp, state, output) = setup();
    let cache = Cache::new(&state, "test".into()).unwrap();
    let root = Root::open(&output, true, Some(Arc::new(FailManifest))).unwrap();
    let id = serde_json::json!({"route":"synthetic"});
    assert!(
        publish_batch(
            &cache,
            &output,
            &root,
            &id,
            "audio-segments",
            &input(),
            &CancellationToken::new()
        )
        .is_err()
    );
    assert_eq!(std::fs::read_dir(&output).unwrap().count(), 0);
    assert!(
        lookup_batch(&cache, &output, &root, &id, "audio-segments")
            .unwrap()
            .is_none()
    );
}

#[test]
fn cancel_before_cas_cleans_and_ambiguous_commit_retains() {
    for effect in [1, 2] {
        let (_temp, state, output) = setup();
        let cache = Cache::new(&state, "test".into()).unwrap();
        let root = Root::open(&output, true, None).unwrap();
        let id = serde_json::json!({"route":"synthetic"});
        TEST_EFFECT.with(|value| value.set(effect));
        let result = publish_batch(
            &cache,
            &output,
            &root,
            &id,
            "audio-segments",
            &input(),
            &CancellationToken::new(),
        );
        TEST_EFFECT.with(|value| value.set(0));
        assert!(result.is_err());
        let lookup = lookup_batch(&cache, &output, &root, &id, "audio-segments").unwrap();
        assert_eq!(lookup.is_some(), effect == 2);
        assert_eq!(
            std::fs::read_dir(&output).unwrap().count(),
            usize::from(effect == 2)
        );
    }
}
