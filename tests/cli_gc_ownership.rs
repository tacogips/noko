//! `gc` scope conflicts, artifact ownership, and kept directories.
#![cfg(unix)]
mod cli_gc_support;
use cli_gc_support::{Workspace, artifact, mark, private_dir, sessions, skipped, store};
use noko_session::SessionStatus::Completed;

const AGE: [&str; 2] = ["--results-max-age-days", "1"];

#[test]
fn narrow_scope_with_an_explicit_store_is_a_usage_error() {
    let ws = Workspace::new();
    private_dir(&ws.project.join(".noko"));
    let user = ws.app.join("sessions");
    let project = ws.project.join(".noko/sessions");
    let explicit = ws.project.join("elsewhere");
    for dir in [&user, &project, &explicit] {
        store(dir, &[("done", Completed)]);
    }
    for scope in ["user", "project"] {
        for value in ["elsewhere", ""] {
            let args = [
                &["gc", "--scope", scope, "--session-store", value][..],
                &AGE,
            ]
            .concat();
            let output = ws.noko(&args);
            let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
            assert_eq!(output.status.code(), Some(2), "{scope}: {stderr}");
            assert!(
                stderr.contains("--session-store cannot be combined with --scope")
                    && stderr.contains("--scope all"),
                "{stderr}"
            );
        }
    }
    assert_eq!(
        [sessions(&user), sessions(&project), sessions(&explicit)],
        [1; 3]
    );
}

#[test]
fn kept_directories_stay_pending_and_listed() {
    let ws = Workspace::new();
    let explicit = ws.project.join("elsewhere");
    store(&explicit, &[("done", Completed)]);
    let kept = artifact(&ws.app.join("artifacts"), "done");
    let args = [&["gc", "--session-store", "elsewhere"][..], &AGE].concat();
    let dry = [&args[..], &["--dry-run"]].concat();
    let expected = skipped(&kept, "done", "artifactRootNotBoundToStore");
    ws.ok(&args);
    for value in [ws.ok(&dry), ws.ok(&args), ws.ok(&dry)] {
        let target = &value["targets"][0];
        assert_eq!(target["results"]["pendingCleanupCount"], 1, "{value}");
        assert_eq!(target["skippedArtifacts"], expected, "{value}");
    }
    // Listed even when the run has no results policy to apply.
    let value = ws.ok(&["gc", "--session-store", "elsewhere", "--dry-run"]);
    assert_eq!(value["targets"][0]["skippedArtifacts"], expected, "{value}");
    std::fs::remove_dir_all(kept.parent().unwrap()).unwrap();
    let value = ws.ok(&args);
    let target = &value["targets"][0];
    assert_eq!(target["results"]["pendingCleanupCount"], 0, "{value}");
    assert!(target.get("skippedArtifacts").is_none(), "{value}");
}

#[test]
fn marker_of_another_store_protects_a_directory_in_an_owned_root() {
    let ws = Workspace::new();
    let user = ws.app.join("sessions");
    store(&user, &[("done", Completed)]);
    let file = artifact(&ws.app.join("artifacts"), "done");
    mark(&file, "done", &ws.project.join("elsewhere"));
    let value = ws.ok(&[&["gc", "--scope", "user"][..], &AGE].concat());
    assert!(file.exists(), "{value}");
    assert_eq!(
        value["targets"][0]["skippedArtifacts"],
        skipped(&file, "done", "artifactOwnedByAnotherStore"),
        "{value}"
    );
    assert_eq!(sessions(&user), 0);
}
