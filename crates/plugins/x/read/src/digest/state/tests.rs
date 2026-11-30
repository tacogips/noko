#![cfg(unix)]

use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    sync::Barrier,
};

use super::*;

const NOW: &str = "2026-06-23T04:05:00Z";

fn now() -> InstantUtc {
    NOW.parse().unwrap()
}

fn private_root() -> (tempfile::TempDir, PathBuf) {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
    (temp, path)
}

fn context<'a>(
    root: Option<&'a Path>,
    config: &'a Value,
    input: &'a Value,
    env: &'a EnvMap,
) -> DigestStateContext<'a> {
    DigestStateContext {
        state_root: root,
        working_directory: None,
        artifact_directory: None,
        config,
        workflow_input: input,
        workflow_id: Some("fixture-flow"),
        env,
    }
}

fn payload(cursor: &str, reply: &str) -> Value {
    json!({"upstream":[{"output":{"payload":{
        "maxFetchedPostId":cursor, "shouldSendTelegram":true, "replyText":reply,
        "topicDigests":[{"topic":"invented"}],
    }}}]})
}

#[test]
fn file_state_round_trip_and_empty_cursor_have_exact_local_effects() {
    let (_temp, root) = private_root();
    let config = json!({});
    let input = json!({"accountUsername":"@explicit","stateFile":"deep/digest.json"});
    let mut env = EnvMap::new();
    env.insert("NOKO_X_DIGEST_ACCOUNT_USERNAME".into(), "other".into());
    env.insert("RIELA_X_DIGEST_ACCOUNT_USERNAME".into(), "lower".into());
    env.insert("X_GW_ACCOUNT_USERNAME".into(), "lowest".into());
    env.insert("NOKO_X_DIGEST_LOOKBACK_MINUTES".into(), "75".into());
    env.insert("RIELA_X_DIGEST_LOOKBACK_MINUTES".into(), "88".into());
    env.insert("RIELA_X_DIGEST_MAX_POSTS".into(), "999".into());
    let cx = context(Some(&root), &config, &input, &env);
    let cancel = CancellationToken::new();
    let read = read_state(&cx, now(), &cancel).unwrap();
    assert_eq!(read["accountUsername"], "@explicit");
    assert_eq!(read["accountUsernameBare"], "explicit");
    assert_eq!(read["requestedAt"], NOW);
    assert_eq!(read["windowStartIso"], "2026-06-23T02:50:00Z");
    assert_eq!(read["lookbackMinutes"], 75);
    assert_eq!(read["maxPosts"], 50);
    assert_eq!(read["sinceId"], "");
    assert_eq!(read["previousState"], json!({}));
    assert_eq!(read["when"]["always"], true);
    assert!(!root.join("deep").exists());

    let no_write = persist_state(&cx, &payload("", "   "), now(), &cancel).unwrap();
    assert_eq!(no_write["persisted"], false);
    assert_eq!(no_write["when"]["should_send_telegram"], false);
    assert!(!root.join("deep").exists());
    let written = persist_state(&cx, &payload("124", "invented message"), now(), &cancel).unwrap();
    assert_eq!(written["persisted"], true);
    assert_eq!(written["stateBackend"], "file");
    assert_eq!(written["stateFile"], "deep/digest.json");
    assert_eq!(written["when"]["should_send_telegram"], true);
    let state = root.join("deep/digest.json");
    assert_eq!(
        fs::metadata(&state).unwrap().permissions().mode() & 0o777,
        0o600
    );
    let read = read_state(&cx, now(), &cancel).unwrap();
    assert_eq!(read["sinceId"], "124");
    assert_eq!(
        read["previousState"],
        json!({"lastPostId":"124","updatedAt":NOW,"retainedTopicCount":1})
    );
    let bad = persist_state(&cx, &payload("invented path", ""), now(), &cancel).unwrap_err();
    assert_eq!(bad.code, XErrorCode::ValidationError);
    assert_eq!(read_state(&cx, now(), &cancel).unwrap()["sinceId"], "124");
}

#[test]
fn account_precedence_and_missing_state_have_no_personal_or_path_default() {
    let (_temp, root) = private_root();
    let config = json!({});
    let input = json!({});
    let cancel = CancellationToken::new();
    let mut env = EnvMap::new();
    assert_eq!(
        read_state(&context(Some(&root), &config, &input, &env), now(), &cancel)
            .unwrap_err()
            .code,
        XErrorCode::ValidationError
    );
    for (name, account) in [
        ("X_GW_ACCOUNT_USERNAME", "lowest"),
        ("RIELA_X_DIGEST_ACCOUNT_USERNAME", "middle"),
        ("NOKO_X_DIGEST_ACCOUNT_USERNAME", "highest"),
    ] {
        env.insert(name.into(), account.into());
        let result =
            read_state(&context(Some(&root), &config, &input, &env), now(), &cancel).unwrap();
        assert_eq!(result["accountUsername"], account);
    }
    let err = read_state(&context(None, &config, &input, &env), now(), &cancel).unwrap_err();
    assert_eq!(err.code, XErrorCode::PermissionDenied);
    assert!(fs::read_dir(root).unwrap().next().is_none());
}

#[test]
fn separately_authorized_file_roots_enforce_prefixes_mode_and_symlinks() {
    let (_work, working) = private_root();
    let (_art, artifacts) = private_root();
    let (_out, outside) = private_root();
    let config = json!({});
    let env = EnvMap::new();
    let cancel = CancellationToken::new();
    let artifact = artifacts.join("artifact-state.json");
    let private_input = json!({"accountUsername":"fixture","stateFile":".private/digest.json"});
    let mut private_work = context(None, &config, &private_input, &env);
    private_work.working_directory = Some(&working);
    assert_eq!(
        persist_state(&private_work, &payload("124", ""), now(), &cancel).unwrap()["persisted"],
        true
    );
    fs::set_permissions(&working, fs::Permissions::from_mode(0o755)).unwrap();
    for (filename, allowed) in [
        (".riela-data/digest.json".to_owned(), true),
        (
            working
                .join(".private/digest.json")
                .to_string_lossy()
                .into_owned(),
            true,
        ),
        (artifact.to_string_lossy().into_owned(), true),
        ("out-of-prefix/state.json".to_owned(), false),
        (
            working
                .join("out-of-prefix/state.json")
                .to_string_lossy()
                .into_owned(),
            false,
        ),
        (
            outside.join("foreign.json").to_string_lossy().into_owned(),
            false,
        ),
        (".riela-data/../other.json".to_owned(), false),
    ] {
        let input = json!({"accountUsername":"fixture","stateFile":filename});
        let mut cx = context(None, &config, &input, &env);
        cx.working_directory = Some(&working);
        if filename.starts_with('/') || allowed {
            cx.artifact_directory = Some(&artifacts);
        }
        let result = persist_state(&cx, &payload("125", "private"), now(), &cancel);
        if allowed {
            assert_eq!(result.unwrap()["persisted"], true);
            assert_eq!(read_state(&cx, now(), &cancel).unwrap()["sinceId"], "125");
        } else {
            assert_eq!(
                result.unwrap_err().code,
                XErrorCode::PermissionDenied,
                "{filename}"
            );
        }
    }
    fs::set_permissions(&artifact, fs::Permissions::from_mode(0o644)).unwrap();
    let input = json!({"accountUsername":"fixture","stateFile":artifact});
    let mut cx = context(None, &config, &input, &env);
    cx.artifact_directory = Some(&artifacts);
    assert_eq!(
        read_state(&cx, now(), &cancel).unwrap_err().code,
        XErrorCode::PermissionDenied
    );
    fs::remove_file(&artifact).unwrap();
    let sentinel = outside.join("foreign.json");
    fs::write(&sentinel, b"external fixture bytes").unwrap();
    symlink(&sentinel, &artifact).unwrap();
    assert_eq!(
        persist_state(&cx, &payload("126", "private"), now(), &cancel)
            .unwrap_err()
            .code,
        XErrorCode::PermissionDenied
    );
    assert_eq!(fs::read(&sentinel).unwrap(), b"external fixture bytes");
}

#[test]
fn sqlite_round_trip_is_a_private_namespaced_store() {
    let (_temp, root) = private_root();
    let env = EnvMap::new();
    let cancel = CancellationToken::new();
    let input = json!({"accountUsername":"fixture","stateBackend":"file"});
    let mut first =
        json!({"stateBackend":"kv","kvRoot":"migration/state","stateStoreId":"fixture.digest"});
    assert_eq!(
        read_state(&context(Some(&root), &first, &input, &env), now(), &cancel).unwrap()["sinceId"],
        ""
    );
    assert!(!root.join("migration").exists());
    for (scope, key, id) in [
        ("one", "a", "111"),
        ("two", "a", "112"),
        ("one", "b", "113"),
    ] {
        first["stateScope"] = json!(scope);
        first["stateKey"] = json!(key);
        let cx = context(Some(&root), &first, &input, &env);
        let result = persist_state(&cx, &payload(id, ""), now(), &cancel).unwrap();
        assert_eq!(result["stateBackend"], "kv");
        assert_eq!(result["stateFile"], "");
        assert_eq!(result["stateScope"], scope);
        assert_eq!(result["stateKey"], key);
    }
    let db = root.join("migration/state/fixture.digest.sqlite");
    assert!(fs::read(&db).unwrap().starts_with(b"SQLite format 3\0"));
    assert_eq!(
        fs::metadata(&db).unwrap().permissions().mode() & 0o777,
        0o600
    );
    for (scope, key, id) in [
        ("one", "a", "111"),
        ("two", "a", "112"),
        ("one", "b", "113"),
    ] {
        first["stateScope"] = json!(scope);
        first["stateKey"] = json!(key);
        let result =
            read_state(&context(Some(&root), &first, &input, &env), now(), &cancel).unwrap();
        assert_eq!(result["sinceId"], id);
        assert_eq!(result["stateStorePath"], json!(db));
    }
    let files: Vec<_> = fs::read_dir(db.parent().unwrap())
        .unwrap()
        .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    assert_eq!(files.len(), 2);
    assert!(
        files
            .iter()
            .all(|file| !file.starts_with(".x-digest-work-"))
    );
}

#[test]
fn kv_namespace_matches_legacy_identifier_and_label_limits() {
    let (_temp, root) = private_root();
    let env = EnvMap::new();
    let cancel = CancellationToken::new();
    let input = json!({"accountUsername":"fixture"});
    let mut config = json!({"stateBackend":"kv","stateStoreId":"fixture.namespaced-v1",
        "stateScope":"s".repeat(512), "stateKey":"k".repeat(1024)});
    let cx = context(Some(&root), &config, &input, &env);
    assert_eq!(
        persist_state(&cx, &payload("102", ""), now(), &cancel).unwrap()["persisted"],
        true
    );
    assert_eq!(read_state(&cx, now(), &cancel).unwrap()["sinceId"], "102");
    for (key, bad) in [
        ("stateStoreId", "/foreign".to_owned()),
        ("stateStoreId", ".leading".to_owned()),
        ("stateStoreId", "x".repeat(129)),
        ("stateScope", "é".repeat(257)),
        ("stateKey", "k".repeat(1025)),
        ("stateScope", " untrimmed".to_owned()),
        ("stateKey", "untrimmed ".to_owned()),
    ] {
        let previous = std::mem::replace(&mut config[key], json!(bad));
        let cx = context(Some(&root), &config, &input, &env);
        assert_eq!(
            read_state(&cx, now(), &cancel).unwrap_err().code,
            XErrorCode::ValidationError
        );
        config[key] = previous;
    }
}

#[test]
fn concurrent_sqlite_updates_keep_all_scopes_and_reject_foreign_sidecars() {
    let (_temp, root) = private_root();
    let env = EnvMap::new();
    let start = Barrier::new(6);
    thread::scope(|scope| {
        for index in 0..6 {
            let root = &root;
            let env = &env;
            let start = &start;
            scope.spawn(move || {
                let config = json!({"stateBackend":"kv","stateScope":format!("worker{index}")});
                let input = json!({});
                start.wait();
                persist_state(
                    &context(Some(root), &config, &input, env),
                    &payload(&(index + 101).to_string(), ""),
                    now(),
                    &CancellationToken::new(),
                )
                .unwrap();
            });
        }
    });
    let cancel = CancellationToken::new();
    let input = json!({"accountUsername":"fixture"});
    for index in 0..6 {
        let config = json!({"stateBackend":"kv","stateScope":format!("worker{index}")});
        let result =
            read_state(&context(Some(&root), &config, &input, &env), now(), &cancel).unwrap();
        assert_eq!(result["sinceId"], (index + 101).to_string());
    }
    let data = root.join("kv/x-digest.sqlite");
    let original = fs::read(&data).unwrap();
    let sidecar = root.join("kv/x-digest.sqlite-wal");
    fs::write(&sidecar, b"foreign unsynchronized SQLite journal").unwrap();
    fs::set_permissions(&sidecar, fs::Permissions::from_mode(0o600)).unwrap();
    let config = json!({"stateBackend":"kv"});
    let cx = context(Some(&root), &config, &input, &env);
    assert_eq!(
        persist_state(&cx, &payload("999", ""), now(), &cancel)
            .unwrap_err()
            .code,
        XErrorCode::InternalError
    );
    assert_eq!(fs::read(data).unwrap(), original);
    assert!(sidecar.is_file());
}

#[test]
fn rejected_output_or_cancellation_cannot_write_either_backend() {
    for backend in ["file", "kv"] {
        let (_temp, root) = private_root();
        let env = EnvMap::new();
        let cancel = CancellationToken::new();
        let config = json!({"stateBackend":backend,"stateFile":"new/state.json"});
        let input = json!({"accountUsername":"fixture"});
        let cx = context(Some(&root), &config, &input, &env);
        let rejected = persist_state_checked(
            &cx,
            &payload("102", "some fixture text"),
            now(),
            &cancel,
            |output| {
                assert_eq!(output["stateBackend"], backend);
                assert_eq!(output["persisted"], true);
                assert_eq!(output["maxFetchedPostId"], "102");
                false
            },
        )
        .unwrap_err();
        assert_eq!(rejected.code, XErrorCode::ValidationError);
        assert!(fs::read_dir(&root).unwrap().next().is_none());

        cancel.cancel();
        assert_eq!(
            persist_state(&cx, &payload("102", ""), now(), &cancel)
                .unwrap_err()
                .code,
            XErrorCode::NetworkFailure
        );
        assert!(fs::read_dir(&root).unwrap().next().is_none());
    }
}
