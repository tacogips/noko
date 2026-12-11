use super::*;
use crate::builtin_execution::media::custody::{lookup, publish};
use tokio_util::sync::CancellationToken;

const CHILD_ROOT: &str = "NOKO_MEDIA_RECOVERY_TEST_ROOT";

#[test]
fn cross_process_recovery_child() {
    let Some(base) = std::env::var_os(CHILD_ROOT) else {
        return;
    };
    let base = Path::new(&base);
    let state = base.join("state");
    let output = base.join("output");
    let root = noko_fsafe::Root::open(&output, true, None).unwrap();
    let cache = Cache::new(&state, "workflow".into()).unwrap();
    let identity = serde_json::json!({"request":"cross-process"});
    let (winner, _) = publish(
        &cache,
        &output,
        &root,
        &identity,
        "wav",
        b"RIFF....WAVE",
        &CancellationToken::new(),
    )
    .unwrap();
    let _guard = lock(&cache).unwrap();
    start(&cache, &identity, &winner).unwrap();
    let mut loser = winner.clone();
    loser.file_path = output.join(format!("tts-{}.wav", uuid::Uuid::new_v4()));
    start(&cache, &identity, &loser).unwrap();
    std::fs::write(&loser.file_path, b"RIFF....WAVE").unwrap();
    std::fs::write(
        format!("{}.manifest", loser.file_path.display()),
        serde_json::to_vec(&loser).unwrap(),
    )
    .unwrap();
    std::fs::write(
        base.join("winner.json"),
        serde_json::to_vec(&winner).unwrap(),
    )
    .unwrap();
    std::fs::write(base.join("loser.json"), serde_json::to_vec(&loser).unwrap()).unwrap();
}

#[test]
fn cross_process_recovery_verifies_catalog_winner_and_removes_loser() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let state = base.join("state");
    let output = base.join("output");
    std::fs::create_dir(&state).unwrap();
    std::fs::create_dir(&output).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&state, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let child = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "builtin_execution::media::custody::recovery::cross_process_tests::cross_process_recovery_child",
            "--nocapture",
        ])
        .env(CHILD_ROOT, &base)
        .output()
        .unwrap();
    assert!(
        child.status.success(),
        "child failed: {}",
        String::from_utf8_lossy(&child.stderr)
    );
    let winner: MediaArtifactReference =
        serde_json::from_slice(&std::fs::read(base.join("winner.json")).unwrap()).unwrap();
    let loser: MediaArtifactReference =
        serde_json::from_slice(&std::fs::read(base.join("loser.json")).unwrap()).unwrap();
    assert!(winner.file_path.exists());
    assert!(loser.file_path.exists());
    let root = noko_fsafe::Root::open(&output, true, None).unwrap();
    let cache = Cache::new(&state, "workflow".into()).unwrap();
    assert_eq!(
        lookup(
            &cache,
            &output,
            &root,
            &serde_json::json!({"request":"cross-process"})
        )
        .unwrap(),
        Some(winner.clone())
    );
    assert!(verify_reference(&output, &root, &winner));
    assert!(!loser.file_path.exists());
    assert!(!Path::new(&format!("{}.manifest", loser.file_path.display())).exists());
    assert!(!std::fs::read_dir(&state).unwrap().any(|entry| {
        entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with("media-attempt-")
    }));
}
