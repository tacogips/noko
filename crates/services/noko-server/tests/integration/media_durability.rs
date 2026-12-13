//! Cross-process checks of the durable binding store used by media custody.
//! These checks do not exercise media publication or its recovery lock.

use noko_flock::{LockFile, LockMode};
use noko_memory::cache::BindingStore;
use serde_json::{Value, json};
use std::{os::unix::fs::PermissionsExt, path::Path, process::Command};

const SCOPE: &str = "media-integration-workflow";
const ROOT_VARIABLE: &str = "NOKO_MEDIA_BINDING_TEST_ROOT";

fn digest(bytes: &[u8]) -> String {
    ring::digest::digest(&ring::digest::SHA256, bytes)
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

fn identity() -> Value {
    json!({"request": "synthetic speech"})
}

fn expected() -> (String, Value) {
    let key = digest(identity().to_string().as_bytes());
    let binding = json!({
        "identity": identity(),
        "reference": {"sha256": digest(b"RIFF....WAVE"), "fingerprint": key}
    });
    (key, binding)
}

fn with_store<T>(root: &Path, action: impl FnOnce(&BindingStore) -> T) -> T {
    let lock = LockFile::open(&root.join("integration.lock")).unwrap();
    lock.lock(LockMode::Exclusive).unwrap();
    let pinned = noko_fsafe::Root::open(root, true, None).unwrap();
    let store = BindingStore::new(root, pinned.identity());
    let result = action(&store);
    lock.unlock().unwrap();
    result
}

#[test]
fn media_binding_store_child_verifies_winner() {
    let Some(root) = std::env::var_os(ROOT_VARIABLE) else {
        return;
    };
    let (key, binding) = expected();
    with_store(Path::new(&root), |store| {
        assert_eq!(store.get(SCOPE, &key, 8192).unwrap(), Some(binding.clone()));
        assert!(
            !store
                .insert_if_absent(SCOPE, &key, &json!({"other": true}), 8192)
                .unwrap()
        );
        assert_eq!(store.get(SCOPE, &key, 8192).unwrap(), Some(binding));
    });
}

#[test]
fn media_binding_store_reopens_in_another_process_and_preserves_first_winner() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let (key, binding) = expected();
    with_store(&root, |store| {
        assert!(store.insert_if_absent(SCOPE, &key, &binding, 8192).unwrap());
    });

    let output = Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "media_durability::media_binding_store_child_verifies_winner",
            "--nocapture",
        ])
        .env(ROOT_VARIABLE, &root)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "child failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );

    assert!(
        String::from_utf8_lossy(&output.stdout).contains("1 passed"),
        "child test did not run: {}",
        String::from_utf8_lossy(&output.stdout)
    );

    with_store(&root, |store| {
        assert_eq!(store.get(SCOPE, &key, 8192).unwrap(), Some(binding));
        assert_eq!(store.get("another-workflow", &key, 8192).unwrap(), None);
    });
}
