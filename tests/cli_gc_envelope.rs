//! Riela-compatible `gc --output json` targets and Riela store admission.
use chrono::{TimeZone, Utc};
use noko_session::{SessionId, SessionSnapshot, SessionStatus};
use noko_store_sqlite::SqliteStore;
use noko_workflow::model::WorkflowId;
use serde_json::{Value, json};
use std::{
    path::{Path, PathBuf},
    process::{Command, Output},
};

fn noko(home: &Path, cwd: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("HOME", home)
        .current_dir(cwd)
        .args(args)
        .output()
        .unwrap()
}

fn report(output: &Output) -> Value {
    serde_json::from_slice(&output.stdout).unwrap_or_else(|error| {
        panic!("{error}: {}", String::from_utf8_lossy(&output.stderr));
    })
}

fn ok(output: &Output) -> Value {
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    report(output)
}

fn set_mode(path: &Path, mode: u32) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
}

fn private_dir(path: &Path) {
    std::fs::create_dir_all(path).unwrap();
    set_mode(path, 0o700);
}

/// A temporary HOME and a separate project directory below it.
fn workspace() -> (tempfile::TempDir, PathBuf, PathBuf) {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let project = home.join("project");
    private_dir(&project);
    (temp, home, project)
}

fn store(dir: &Path, sessions: &[(&str, SessionStatus)]) {
    private_dir(dir);
    let database = noko_store_sqlite::schema::open(dir).unwrap();
    let store = SqliteStore::from_database(database);
    let time = Utc.timestamp_opt(1, 0).unwrap();
    for (id, status) in sessions {
        let snapshot = SessionSnapshot {
            session_id: SessionId::new(*id).unwrap(),
            root_session_id: SessionId::new(*id).unwrap(),
            parent_session_id: None,
            workflow_id: WorkflowId::new("fixture").unwrap(),
            status: *status,
            failure_kind: None,
            current_step_id: None,
            created_at: time,
            updated_at: time,
            executions: vec![],
            messages: vec![],
            variables: json!({}),
            recovery_lineage: None,
            metadata: json!({}),
        };
        store
            .create_owned_snapshot(&snapshot, noko_workflow::LOCAL_OWNER, "fixture")
            .unwrap();
    }
}

fn sessions(dir: &Path) -> i64 {
    noko_store_sqlite::Connection::open(dir.join("runtime-message-log.sqlite"))
        .unwrap()
        .query_row("SELECT count(*) FROM workflow_runtime_snapshots", [], |r| {
            r.get(0)
        })
        .unwrap()
}

fn target<'a>(report: &'a Value, kind: &str) -> &'a Value {
    report["targets"]
        .as_array()
        .unwrap()
        .iter()
        .find(|target| target["kind"] == kind)
        .unwrap_or_else(|| panic!("no {kind} target: {report}"))
}

/// Every object key that Riela emits must also be present in Noko's report.
fn assert_has_keys(riela: &Value, noko: &Value, path: &str) {
    let Some(object) = riela.as_object() else {
        return;
    };
    for (key, value) in object {
        // `definitions` is not collected by Noko gc.
        if key == "definitions" {
            continue;
        }
        let found = noko
            .get(key)
            .unwrap_or_else(|| panic!("missing {path}/{key}: {noko}"));
        assert_has_keys(value, found, &format!("{path}/{key}"));
    }
}

#[test]
fn shared_riela_fixture_runs_and_gc_emits_riela_targets() {
    let (_temp, home, project) = workspace();
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let fixture = root.join("testdata/parity/fixtures/retention/riela");
    let scenario = fixture.join("synthetic-worker/mock-scenario.json");
    let run = ok(&noko(
        &home,
        &project,
        &[
            "workflow",
            "run",
            "synthetic-worker",
            "--workflow-definition-dir",
            fixture.to_str().unwrap(),
            "--mock-scenario",
            scenario.to_str().unwrap(),
            "--session-store",
            "sessions",
            "--artifact-root",
            "artifacts",
            "--output",
            "json",
        ],
    ));
    assert_eq!(run["status"], "completed", "{run}");
    let recorded: Value = serde_json::from_slice(
        &std::fs::read(
            root.join("testdata/parity/expected/feat-surface-gc-sweep-e4a1afec.riela.json"),
        )
        .unwrap(),
    )
    .unwrap();
    let args = [
        "gc",
        "--scope",
        "all",
        "--session-store",
        "sessions",
        "--results-max-age-days",
        "1",
        "--results-max-total-bytes",
        "1",
        "--output",
        "json",
    ];
    let mut preview_args = args.to_vec();
    preview_args.push("--dry-run");
    for (step, args, dry) in [(2, preview_args.as_slice(), true), (4, &args[..], false)] {
        let value = ok(&noko(&home, &project, args));
        let riela = &recorded["evidence"]["steps"][step]["events"][0];
        assert_eq!(value["dryRun"], dry);
        assert_eq!(value["dry_run"], dry);
        assert_eq!(value["trigger"], riela["trigger"]);
        assert_eq!(value["removed"], json!([]));
        let explicit = target(&value, "explicit");
        let expected = riela["targets"]
            .as_array()
            .unwrap()
            .iter()
            .find(|target| target["kind"] == "explicit")
            .unwrap();
        assert_has_keys(expected, explicit, "explicit");
        assert_eq!(explicit["status"], "completed");
        for key in [
            "state",
            "policySource",
            "policy",
            "selectedCount",
            "removedCount",
            "capAchieved",
            "protected",
            "protectedFamilies",
            "pendingCleanupCount",
            "workLimitReached",
            "orphanSessionCount",
        ] {
            assert_eq!(
                explicit["results"][key], expected["results"][key],
                "results/{key}"
            );
        }
        for category in ["messages", "logs"] {
            for key in ["state", "policySource", "policy", "selectedCount"] {
                assert_eq!(
                    explicit[category].get(key),
                    expected[category].get(key),
                    "{category}/{key}"
                );
            }
        }
        assert_eq!(
            explicit["messages"]["removedCount"],
            expected["messages"]["removedCount"]
        );
        assert!(explicit["results"]["selectedBytes"].as_u64().unwrap() > 0);
        assert_eq!(
            explicit["results"]["removedBytes"],
            if dry {
                json!(0)
            } else {
                explicit["results"]["selectedBytes"].clone()
            }
        );
        // Noko's own fields remain.
        assert_eq!(value["results"]["selectedFamilies"], 1);
        assert_eq!(value["results"]["deletedFamilies"], u8::from(!dry));
        assert_eq!(
            explicit["reclamation"].as_array().unwrap().len(),
            usize::from(!dry)
        );
    }
    assert_eq!(sessions(&project.join("sessions")), 0);
}

#[test]
fn scope_selects_stores_and_reports_protected_families() {
    let (_temp, home, project) = workspace();
    let user = home.join(".noko/nokoapp/sessions");
    let local = project.join(".noko/sessions");
    let explicit = project.join("elsewhere");
    private_dir(&home.join(".noko"));
    private_dir(&home.join(".noko/nokoapp"));
    private_dir(&project.join(".noko"));
    for dir in [&user, &local, &explicit] {
        store(
            dir,
            &[
                ("done", SessionStatus::Completed),
                ("live", SessionStatus::Running),
            ],
        );
    }
    let run = |scope: &str, dry: bool| {
        let mut args = vec![
            "gc",
            "--scope",
            scope,
            "--results-max-age-days",
            "1",
            "--output",
            "json",
        ];
        if scope == "all" {
            args.extend(["--session-store", "elsewhere"]);
        }
        if dry {
            args.push("--dry-run");
        }
        ok(&noko(&home, &project, &args))
    };
    let kinds = |value: &Value| -> Vec<String> {
        value["targets"]
            .as_array()
            .unwrap()
            .iter()
            .map(|t| t["kind"].as_str().unwrap().to_owned())
            .collect()
    };
    let preview = run("all", true);
    assert_eq!(kinds(&preview), ["user", "project", "explicit"]);
    for entry in preview["targets"].as_array().unwrap() {
        assert_eq!(entry["results"]["selectedCount"], 1, "{entry}");
        assert_eq!(entry["results"]["removedCount"], 0);
        assert_eq!(
            entry["results"]["protected"],
            json!({"nonterminalOrConflictingStatus": 1})
        );
        assert_eq!(
            entry["results"]["protectedFamilies"],
            json!([{"rootId": "live", "reason": "nonterminalOrConflictingStatus"}])
        );
    }
    // Totals keep Noko's top-level fields consistent with the targets.
    assert_eq!(preview["results"]["selectedFamilies"], 3);
    assert_eq!(
        [sessions(&user), sessions(&local), sessions(&explicit)],
        [2; 3]
    );

    let applied = run("project", false);
    assert_eq!(kinds(&applied), ["project"]);
    assert_eq!(target(&applied, "project")["results"]["removedCount"], 1);
    assert_eq!(
        [sessions(&user), sessions(&local), sessions(&explicit)],
        [2, 1, 2]
    );

    let applied = run("user", false);
    assert_eq!(kinds(&applied), ["user"]);
    assert_eq!(
        [sessions(&user), sessions(&local), sessions(&explicit)],
        [1, 1, 2]
    );
}

#[test]
fn keep_forever_override_fails_before_any_target_changes() {
    let (_temp, home, project) = workspace();
    let explicit = project.join("elsewhere");
    store(&explicit, &[("done", SessionStatus::Completed)]);
    private_dir(&project.join(".noko"));
    std::fs::write(
        project.join(".noko/config.json"),
        r#"{"retention":{"results":{"keepForever":true}}}"#,
    )
    .unwrap();
    let output = noko(
        &home,
        &project,
        &[
            "gc",
            "--scope",
            "all",
            "--session-store",
            "elsewhere",
            "--results-max-age-days",
            "1",
        ],
    );
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stderr).contains("keepForever is enabled"));
    assert_eq!(sessions(&explicit), 1);
}

#[test]
fn failed_target_is_reported_and_other_targets_still_run() {
    let (_temp, home, project) = workspace();
    private_dir(&home.join(".noko"));
    private_dir(&home.join(".noko/nokoapp"));
    let user = home.join(".noko/nokoapp/sessions");
    private_dir(&user);
    std::fs::write(user.join("runtime-message-log.sqlite"), b"not a database").unwrap();
    let explicit = project.join("elsewhere");
    store(&explicit, &[("done", SessionStatus::Completed)]);
    let output = noko(
        &home,
        &project,
        &[
            "gc",
            "--scope",
            "all",
            "--session-store",
            "elsewhere",
            "--results-max-age-days",
            "1",
            "--output",
            "json",
        ],
    );
    assert_eq!(output.status.code(), Some(1));
    let value = report(&output);
    assert_eq!(target(&value, "user")["status"], "failed");
    assert_eq!(target(&value, "explicit")["status"], "completed");
    assert_eq!(sessions(&explicit), 0);
}

#[test]
fn recent_and_hidden_logs_are_counted_as_protected() {
    let (_temp, home, project) = workspace();
    let logs = project.join(".noko/logs");
    private_dir(&logs);
    std::fs::write(logs.join("recent.log"), b"recent").unwrap();
    std::fs::write(logs.join(".hidden"), b"hidden").unwrap();
    let value = ok(&noko(
        &home,
        &project,
        &["gc", "--scope", "project", "--dry-run", "--output", "json"],
    ));
    let logs = &target(&value, "project")["logs"];
    assert_eq!(
        logs["protected"],
        json!({"hidden": 1, "withinGraceWindow": 1})
    );
    assert_eq!(logs["beforeBytes"], 6);
    assert_eq!(logs["selectedCount"], 0);
}

/// Lay out a captured Riela 0.3.13 generation-13 store as Riela writes it.
fn riela_store(root: &Path, directory_mode: u32, database_mode: u32) -> PathBuf {
    let records = root.join("runtime-records");
    std::fs::create_dir_all(&records).unwrap();
    set_mode(root, directory_mode);
    set_mode(&records, directory_mode);
    let database = records.join("runtime-message-log.sqlite");
    let sql = std::fs::read_to_string(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("testdata/golden/interop/a-session/gen13.sql"),
    )
    .unwrap();
    noko_store_sqlite::Connection::open(&database)
        .unwrap()
        .execute_batch(&sql)
        .unwrap();
    set_mode(&database, database_mode);
    records
}

#[test]
fn riela_store_is_refused_with_a_typed_message_and_left_unchanged() {
    let (_temp, home, project) = workspace();
    // Riela writes directories with mode 0755 and its database with mode 0644.
    let records = riela_store(&project.join("sessions"), 0o755, 0o644);
    let database = records.join("runtime-message-log.sqlite");
    let before = std::fs::read(&database).unwrap();
    for store in ["sessions", "sessions/runtime-records"] {
        for dry in [true, false] {
            let mut args = vec![
                "gc",
                "--session-store",
                store,
                "--results-max-age-days",
                "1",
                "--results-max-total-bytes",
                "1",
                "--output",
                "json",
            ];
            if dry {
                args.push("--dry-run");
            }
            let output = noko(&home, &project, &args);
            let stderr = String::from_utf8_lossy(&output.stderr);
            assert_eq!(output.status.code(), Some(1), "{store}: {stderr}");
            assert!(
                stderr.contains("unsupported Riela session store layout (generation 13)")
                    && stderr.contains("nothing was removed or migrated"),
                "{stderr}"
            );
            let value = report(&output);
            let explicit = target(&value, "explicit");
            assert_eq!(explicit["status"], "failed");
            assert_eq!(explicit["results"]["removedCount"], 0);
            assert_eq!(explicit["reclamation"], json!([]));
            assert_eq!(std::fs::read(&database).unwrap(), before);
            assert!(!records.join(".noko").exists());
        }
    }
}

#[test]
fn riela_store_refusal_names_a_migration_route_that_works() {
    let (_temp, home, project) = workspace();
    // The modes that the refusal message asks the user to set.
    let records = riela_store(&project.join("sessions"), 0o700, 0o600);
    let listed = noko(
        &home,
        &project,
        &[
            "session",
            "list",
            "--session-store",
            "sessions/runtime-records",
            "--output",
            "json",
        ],
    );
    ok(&listed);
    let value = ok(&noko(
        &home,
        &project,
        &[
            "gc",
            "--session-store",
            "sessions/runtime-records",
            "--dry-run",
            "--output",
            "json",
        ],
    ));
    assert_eq!(target(&value, "explicit")["status"], "completed");
    assert!(
        target(&value, "explicit")["results"]["beforeBytes"]
            .as_u64()
            .unwrap()
            > 0
    );
    // The migrated database is still nested, so the store root names it.
    let output = noko(
        &home,
        &project,
        &["gc", "--session-store", "sessions", "--dry-run"],
    );
    assert_eq!(output.status.code(), Some(1));
    assert!(
        String::from_utf8_lossy(&output.stderr)
            .contains(&format!("pass --session-store {}", records.display())),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}

/// User and project stores, each holding one prunable session.
fn user_and_project(home: &Path, project: &Path) -> (PathBuf, PathBuf) {
    private_dir(&home.join(".noko"));
    private_dir(&home.join(".noko/nokoapp"));
    private_dir(&project.join(".noko"));
    let user = home.join(".noko/nokoapp/sessions");
    let local = project.join(".noko/sessions");
    for dir in [&user, &local] {
        store(dir, &[("done", SessionStatus::Completed)]);
    }
    (user, local)
}

fn config(base: &Path, retention: Value) {
    std::fs::write(
        base.join(".noko/config.json"),
        json!({ "retention": retention }).to_string(),
    )
    .unwrap();
}

fn gc(home: &Path, project: &Path, args: &[&str]) -> Output {
    let mut all = vec!["gc", "--output", "json"];
    all.extend_from_slice(args);
    noko(home, project, &all)
}

#[test]
fn user_scope_ignores_project_keep_forever() {
    let (_temp, home, project) = workspace();
    let (user, local) = user_and_project(&home, &project);
    config(
        &project,
        json!({"results": {"keepForever": true}, "logs": {"keepForever": true}}),
    );
    let value = ok(&gc(
        &home,
        &project,
        &["--scope", "user", "--results-max-age-days", "1"],
    ));
    assert_eq!([sessions(&user), sessions(&local)], [0, 1]);
    assert_eq!(value["results"]["state"], "active", "{value}");
    assert_eq!(value["logs"]["state"], "active", "{value}");
}

#[test]
fn project_scope_ignores_home_keep_forever_that_the_project_replaces() {
    let (_temp, home, project) = workspace();
    let (user, local) = user_and_project(&home, &project);
    config(&home, json!({"results": {"keepForever": true}}));
    config(
        &project,
        json!({"results": {"keepForever": false, "maxAgeDays": 30}}),
    );
    ok(&gc(
        &home,
        &project,
        &["--scope", "project", "--results-max-age-days", "1"],
    ));
    assert_eq!([sessions(&user), sessions(&local)], [1, 0]);
}

#[test]
fn empty_messages_settings_follow_results() {
    let (_temp, home, project) = workspace();
    let (_user, local) = user_and_project(&home, &project);
    let database = local.join("runtime-message-log.sqlite");
    noko_store_sqlite::Connection::open(&database)
        .unwrap()
        .execute_batch(
            "CREATE TABLE workflow_messages(workflow_execution_id TEXT, payload_json TEXT, \
             artifact_refs_json TEXT, created_at TEXT); \
             INSERT INTO workflow_messages VALUES('done','payload','[]','1970-01-01 00:00:01');",
        )
        .unwrap();
    config(&project, json!({"messages": {}}));
    let value = ok(&gc(
        &home,
        &project,
        &["--scope", "project", "--results-max-age-days", "1"],
    ));
    assert_eq!(value["messages"]["state"], "followsResults", "{value}");
    assert_eq!(sessions(&local), 0);
    let messages: i64 = noko_store_sqlite::Connection::open(&database)
        .unwrap()
        .query_row("SELECT count(*) FROM workflow_messages", [], |r| r.get(0))
        .unwrap();
    assert_eq!(messages, 0);
}

#[test]
fn failed_logs_step_keeps_its_policy_in_the_report() {
    let (_temp, home, project) = workspace();
    private_dir(&project.join(".noko"));
    std::fs::write(project.join(".noko/logs"), b"not a directory").unwrap();
    let output = gc(&home, &project, &["--scope", "project"]);
    assert_eq!(output.status.code(), Some(1));
    let value = report(&output);
    let entry = target(&value, "project");
    assert_eq!(entry["status"], "failed", "{value}");
    assert_eq!(entry["logs"]["state"], "active");
    assert_eq!(entry["logs"]["policy"], json!({"maxAgeDays": 30}));
    assert_eq!(entry["logs"]["policySource"], "default");
}

#[test]
fn absent_store_reports_a_policy_for_results_but_not_messages() {
    let (_temp, home, project) = workspace();
    private_dir(&project.join(".noko"));
    let value = ok(&gc(
        &home,
        &project,
        &["--scope", "project", "--messages-max-age-days", "1"],
    ));
    let entry = target(&value, "project");
    assert_eq!(entry["messages"]["state"], "active", "{value}");
    assert_eq!(entry["messages"]["policySource"], "override");
    assert!(entry["messages"].get("policy").is_none(), "{value}");
    assert_eq!(entry["results"]["state"], "active");
    assert_eq!(entry["results"]["policy"], json!({"maxAgeDays": 30}));
}

#[test]
fn malformed_project_config_fails_user_scope_before_any_deletion() {
    let (_temp, home, project) = workspace();
    private_dir(&home.join(".noko"));
    private_dir(&home.join(".noko/nokoapp"));
    let user = home.join(".noko/nokoapp/sessions");
    store(&user, &[("done", SessionStatus::Completed)]);
    private_dir(&project.join(".noko"));
    std::fs::write(project.join(".noko/config.json"), b"{not json").unwrap();
    let output = noko(
        &home,
        &project,
        &["gc", "--scope", "user", "--results-max-age-days", "1"],
    );
    assert_eq!(output.status.code(), Some(2));
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("configuration JSON failed"),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(sessions(&user), 1);
}

fn kinds(report: &Value) -> Vec<&str> {
    report["targets"]
        .as_array()
        .unwrap()
        .iter()
        .map(|target| target["kind"].as_str().unwrap())
        .collect()
}

#[test]
fn explicit_store_without_scope_targets_only_that_store() {
    let (_temp, home, project) = workspace();
    let (user, local) = user_and_project(&home, &project);
    let explicit = project.join("elsewhere");
    store(&explicit, &[("done", SessionStatus::Completed)]);
    let args = [
        "--session-store",
        "elsewhere",
        "--results-max-age-days",
        "1",
    ];
    let preview = ok(&gc(&home, &project, &[&args[..], &["--dry-run"]].concat()));
    assert_eq!(kinds(&preview), ["explicit"], "{preview}");
    assert_eq!(
        target(&preview, "explicit")["root"],
        explicit.to_str().unwrap()
    );
    assert_eq!(
        [sessions(&user), sessions(&local), sessions(&explicit)],
        [1; 3]
    );
    let applied = ok(&gc(&home, &project, &args));
    assert_eq!(kinds(&applied), ["explicit"], "{applied}");
    assert_eq!(
        [sessions(&user), sessions(&local), sessions(&explicit)],
        [1, 1, 0]
    );
}

#[test]
fn explicit_store_with_scope_all_widens_to_every_store() {
    let (_temp, home, project) = workspace();
    let (user, local) = user_and_project(&home, &project);
    let explicit = project.join("elsewhere");
    store(&explicit, &[("done", SessionStatus::Completed)]);
    let args = [
        "--scope",
        "all",
        "--session-store",
        "elsewhere",
        "--results-max-age-days",
        "1",
    ];
    let preview = ok(&gc(&home, &project, &[&args[..], &["--dry-run"]].concat()));
    assert_eq!(
        kinds(&preview),
        ["user", "project", "explicit"],
        "{preview}"
    );
    let roots: Vec<_> = preview["targets"]
        .as_array()
        .unwrap()
        .iter()
        .map(|target| PathBuf::from(target["root"].as_str().unwrap()))
        .collect();
    assert_eq!(
        roots,
        [home.join(".noko"), project.join(".noko"), explicit.clone()]
    );
    ok(&gc(&home, &project, &args));
    assert_eq!(
        [sessions(&user), sessions(&local), sessions(&explicit)],
        [0; 3]
    );
}

/// Naming a user or project store keeps that store's own policy, and its logs
/// are not part of the named store.
#[test]
fn explicit_project_store_keeps_project_policy_and_leaves_logs() {
    let (_temp, home, project) = workspace();
    let (user, local) = user_and_project(&home, &project);
    config(&project, json!({"results": {"keepForever": true}}));
    let logs = project.join(".noko/logs");
    private_dir(&logs);
    let old = logs.join("old.log");
    std::fs::write(&old, b"old").unwrap();
    std::fs::File::open(&old)
        .unwrap()
        .set_times(std::fs::FileTimes::new().set_modified(std::time::UNIX_EPOCH))
        .unwrap();
    let value = ok(&gc(&home, &project, &["--session-store", ".noko/sessions"]));
    assert_eq!(kinds(&value), ["project"], "{value}");
    assert_eq!(target(&value, "project")["results"]["state"], "keepForever");
    assert_eq!([sessions(&user), sessions(&local)], [1, 1]);
    assert!(old.exists());
}

#[test]
fn missing_explicit_store_targets_nothing() {
    let (_temp, home, project) = workspace();
    let (user, local) = user_and_project(&home, &project);
    let value = ok(&gc(
        &home,
        &project,
        &["--session-store", "mistyped", "--results-max-age-days", "1"],
    ));
    assert_eq!(value["targets"], json!([]), "{value}");
    assert_eq!([sessions(&user), sessions(&local)], [1, 1]);
}

#[test]
fn empty_explicit_store_is_rejected_instead_of_widening() {
    let (_temp, home, project) = workspace();
    let (user, local) = user_and_project(&home, &project);
    let output = gc(
        &home,
        &project,
        &["--session-store", "", "--results-max-age-days", "1"],
    );
    assert_eq!(output.status.code(), Some(2));
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("--session-store must not be empty"),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!([sessions(&user), sessions(&local)], [1, 1]);
}

/// A session artifact directory with one file.
fn artifact(root: &Path, session_id: &str) -> PathBuf {
    private_dir(root);
    let directory = root.join(session_id);
    private_dir(&directory);
    let file = directory.join("result");
    std::fs::write(&file, b"keep").unwrap();
    file
}

#[test]
fn explicit_store_prune_keeps_artifacts_of_a_same_named_session_elsewhere() {
    for scope in [&["--scope", "all"][..], &[]] {
        let (_temp, home, project) = workspace();
        private_dir(&home.join(".noko"));
        private_dir(&home.join(".noko/nokoapp"));
        let user = home.join(".noko/nokoapp/sessions");
        let explicit = project.join("elsewhere");
        // The same session id in two stores; the user store's session is live.
        store(&user, &[("shared", SessionStatus::Running)]);
        store(&explicit, &[("shared", SessionStatus::Completed)]);
        let owned = artifact(&home.join(".noko/nokoapp/artifacts"), "shared");
        let args = [
            scope,
            &[
                "--session-store",
                "elsewhere",
                "--results-max-age-days",
                "1",
            ],
        ]
        .concat();
        let preview = ok(&gc(&home, &project, &[&args[..], &["--dry-run"]].concat()));
        let applied = ok(&gc(&home, &project, &args));
        assert_eq!(std::fs::read(&owned).unwrap(), b"keep", "{applied}");
        let skipped = json!([{
            "sessionId": "shared",
            "path": owned.parent().unwrap().to_str().unwrap(),
            "reason": "artifactRootNotBoundToStore",
        }]);
        for value in [&preview, &applied] {
            assert_eq!(
                target(value, "explicit")["skippedArtifacts"],
                skipped,
                "{value}"
            );
        }
        let entry = target(&applied, "explicit");
        assert_eq!(entry["results"]["removedCount"], 1, "{applied}");
        assert_eq!(entry["results"]["pendingCleanupCount"], 1, "{applied}");
        assert_eq!([sessions(&user), sessions(&explicit)], [1, 0]);
    }
}

/// The user and project stores own their artifact roots, including when they
/// are named with `--session-store`.
#[test]
fn bound_artifact_directories_are_still_removed() {
    let (_temp, home, project) = workspace();
    let (user, local) = user_and_project(&home, &project);
    let user_file = artifact(&home.join(".noko/nokoapp/artifacts"), "done");
    let local_file = artifact(&project.join(".noko/artifacts"), "done");
    let value = ok(&gc(
        &home,
        &project,
        &[
            "--session-store",
            user.to_str().unwrap(),
            "--results-max-age-days",
            "1",
        ],
    ));
    assert_eq!(kinds(&value), ["user"], "{value}");
    assert!(target(&value, "user").get("skippedArtifacts").is_none());
    assert!(!user_file.exists());
    assert!(local_file.exists());
    assert_eq!([sessions(&user), sessions(&local)], [0, 1]);
    let value = ok(&gc(
        &home,
        &project,
        &["--scope", "project", "--results-max-age-days", "1"],
    ));
    assert!(target(&value, "project").get("skippedArtifacts").is_none());
    assert!(!local_file.exists());
}

/// Each target is judged against the log byte cap on its own.
#[test]
fn top_level_log_cap_is_judged_per_target() {
    let (_temp, home, project) = workspace();
    let user = home.join(".noko/nokoapp/logs");
    let local = project.join(".noko/logs");
    private_dir(&home.join(".noko"));
    private_dir(&home.join(".noko/nokoapp"));
    private_dir(&user);
    private_dir(&project.join(".noko"));
    private_dir(&local);
    std::fs::write(user.join("recent.log"), [b'u'; 60]).unwrap();
    std::fs::write(local.join("recent.log"), [b'p'; 60]).unwrap();
    let run = || {
        ok(&gc(
            &home,
            &project,
            &["--logs-max-total-bytes", "100", "--dry-run"],
        ))
    };
    // Together the targets exceed the cap, but neither does alone.
    let value = run();
    assert_eq!(value["logs"]["remainingBytes"], 120, "{value}");
    assert_eq!(value["logs"]["capAchieved"], true, "{value}");
    // The first target misses its cap and the later one does not.
    std::fs::write(user.join("recent.log"), [b'u'; 101]).unwrap();
    let value = run();
    assert_eq!(kinds(&value), ["user", "project"], "{value}");
    assert_eq!(target(&value, "user")["logs"]["capAchieved"], false);
    assert_eq!(target(&value, "project")["logs"]["capAchieved"], true);
    assert_eq!(value["logs"]["capAchieved"], false, "{value}");
}
