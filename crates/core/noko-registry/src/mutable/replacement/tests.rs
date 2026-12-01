use super::*;
use std::{cell::Cell, fs, os::unix::fs::PermissionsExt};

#[test]
fn operationless_replacement_does_not_invoke_fence() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let registry = base.join("registry");
    let state = registry.join(".registry-state");
    fs::create_dir_all(state.join("locks")).unwrap();
    fs::create_dir_all(state.join("transactions")).unwrap();
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
    fs::set_permissions(
        state.join("transactions"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    fs::create_dir(registry.join("sample")).unwrap();
    fs::write(
        registry.join("sample/workflow.json"),
        br#"{"id":"sample","nodes":[{"id":"run","kind":"agent"}]}"#,
    )
    .unwrap();
    fs::create_dir(base.join("history")).unwrap();
    let owner = MutableRegistry::with_history_home(registry, base.clone(), base.join("history"));
    let opened = owner.open("sample", &|_| true).unwrap();
    let session = owner.catalog_session().unwrap();
    let called = Cell::new(false);
    let result = owner.replace_inner_locked(
        &session,
        "sample",
        Change::Definition {
            expected: &opened.definition_revision,
            target: None,
            transform: &|_, _| {
                Ok(br#"{"id":"sample","nodes":[{"id":"next","kind":"agent"}]}"#.to_vec())
            },
            operation: None,
        },
        &|_| true,
        &|_| Ok(()),
        Some(&|_, _| {
            called.set(true);
            Ok(())
        }),
    );
    assert!(result.is_ok(), "{result:?}");
    assert!(!called.get());
}
