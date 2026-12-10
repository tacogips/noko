//! `session prune` removes artifact directories only for the store that owns them.
#![cfg(unix)]
mod cli_gc_support;
use cli_gc_support::{Workspace, artifact, mark, sessions, skipped, store};
use noko_session::SessionStatus::{Completed, Running};

const UNBOUND: &str = "artifactRootNotBoundToStore";
const FOREIGN: &str = "artifactOwnedByAnotherStore";

#[test]
fn explicit_store_prune_keeps_artifacts_of_a_same_named_session_elsewhere() {
    let ws = Workspace::new();
    let user = ws.app.join("sessions");
    let explicit = ws.project.join("elsewhere");
    store(&user, &[("shared", Running)]);
    store(&explicit, &[("shared", Completed)]);
    let owned = artifact(&ws.app.join("artifacts"), "shared");
    let args = ["session", "prune", "--session-store", "elsewhere"];
    let dry = [&args[..], &["--dry-run"]].concat();
    let preview = ws.ok(&dry);
    let applied = ws.ok(&args);
    assert_eq!(std::fs::read(&owned).unwrap(), b"keep", "{applied}");
    for value in [&preview, &applied] {
        assert_eq!(
            value["skippedArtifacts"],
            skipped(&owned, "shared", UNBOUND),
            "{value}"
        );
    }
    assert_eq!([sessions(&user), sessions(&explicit)], [1, 0]);
}

#[test]
fn skipped_artifacts_stay_listed_until_the_directory_is_gone() {
    let ws = Workspace::new();
    let explicit = ws.project.join("elsewhere");
    store(&explicit, &[("done", Completed)]);
    let kept = artifact(&ws.app.join("artifacts"), "done");
    let args = ["session", "prune", "--session-store", "elsewhere"];
    let dry = [&args[..], &["--dry-run"]].concat();
    let first = ws.ok(&args);
    assert_eq!(first["pendingCleanup"], 1, "{first}");
    for value in [ws.ok(&dry), ws.ok(&args), ws.ok(&dry)] {
        assert_eq!(value["pendingCleanup"], 1, "{value}");
        assert_eq!(
            value["skippedArtifacts"],
            skipped(&kept, "done", UNBOUND),
            "{value}"
        );
    }
    // A run naming another artifact root cannot process it but still lists it.
    let other = [&dry[..], &["--artifact-root", "other-artifacts"]].concat();
    let value = ws.ok(&other);
    assert_eq!(
        value["skippedArtifacts"],
        skipped(&kept, "done", UNBOUND),
        "{value}"
    );
    std::fs::remove_dir_all(kept.parent().unwrap()).unwrap();
    let resolved = ws.ok(&args);
    assert_eq!(resolved["pendingCleanup"], 0, "{resolved}");
    assert!(resolved.get("skippedArtifacts").is_none(), "{resolved}");
}

/// A kept entry must not use up the family limit and block later pruning.
#[test]
fn kept_entries_do_not_block_later_families() {
    let ws = Workspace::new();
    let explicit = ws.project.join("elsewhere");
    store(&explicit, &[("aaa", Completed)]);
    artifact(&ws.app.join("artifacts"), "aaa");
    let args = [
        "session",
        "prune",
        "--session-store",
        "elsewhere",
        "--max-families",
        "1",
    ];
    ws.ok(&args);
    store(&explicit, &[("zzz", Completed)]);
    let value = ws.ok(&args);
    assert_eq!(value["deletedFamilies"], 1, "{value}");
    assert_eq!(sessions(&explicit), 0);
}

#[test]
fn user_and_project_stores_remove_only_their_own_artifacts() {
    let ws = Workspace::new();
    let user = ws.app.join("sessions");
    let project = ws.project.join(".noko/sessions");
    cli_gc_support::private_dir(&ws.project.join(".noko"));
    store(&user, &[("done", Completed)]);
    store(&project, &[("done", Completed)]);
    let user_file = artifact(&ws.app.join("artifacts"), "done");
    let project_file = artifact(&ws.project.join(".noko/artifacts"), "done");
    let value = ws.ok(&["session", "prune", "--session-store", ".noko/sessions"]);
    assert!(value.get("skippedArtifacts").is_none(), "{value}");
    assert!(user_file.exists(), "{value}");
    assert!(!project_file.exists(), "{value}");
    let value = ws.ok(&["session", "prune"]);
    assert!(value.get("skippedArtifacts").is_none(), "{value}");
    assert_eq!(value["pendingCleanup"], 0, "{value}");
    assert!(!user_file.exists(), "{value}");
}

#[test]
fn artifact_root_the_store_does_not_own_is_left_alone() {
    let ws = Workspace::new();
    store(&ws.app.join("sessions"), &[("done", Completed)]);
    let file = artifact(&ws.project.join("shared-artifacts"), "done");
    let value = ws.ok(&["session", "prune", "--artifact-root", "shared-artifacts"]);
    assert!(file.exists(), "{value}");
    assert_eq!(
        value["skippedArtifacts"],
        skipped(&file, "done", UNBOUND),
        "{value}"
    );
}

#[test]
fn ownership_marker_decides_before_the_layout_does() {
    let ws = Workspace::new();
    let user = ws.app.join("sessions");
    let explicit = ws.project.join("elsewhere");
    store(&user, &[("foreign", Completed), ("broken", Completed)]);
    store(&explicit, &[("mine", Completed)]);
    let artifacts = ws.app.join("artifacts");
    let foreign = artifact(&artifacts, "foreign");
    mark(&foreign, "foreign", &explicit);
    let broken = artifact(&artifacts, "broken");
    std::fs::write(broken.parent().unwrap().join(cli_gc_support::MARKER), b"{").unwrap();
    let value = ws.ok(&["session", "prune"]);
    assert!(foreign.exists() && broken.exists(), "{value}");
    let reasons: Vec<_> = value["skippedArtifacts"]
        .as_array()
        .unwrap()
        .iter()
        .map(|entry| entry["reason"].as_str().unwrap())
        .collect();
    assert_eq!(reasons, ["artifactOwnerUnreadable", FOREIGN], "{value}");
    // A marker naming the pruned store binds a directory in a shared root.
    let mine = artifact(&artifacts, "mine");
    mark(&mine, "mine", &explicit);
    let value = ws.ok(&["session", "prune", "--session-store", "elsewhere"]);
    assert!(!mine.exists(), "{value}");
    assert_eq!(value["pendingCleanup"], 0, "{value}");
}

#[test]
fn scope_is_a_usage_error_with_a_way_forward() {
    let ws = Workspace::new();
    let explicit = ws.project.join("elsewhere");
    store(&explicit, &[("done", Completed)]);
    for scope in [&["--scope", "user"][..], &["--scope=project"]] {
        let args = [
            &["session", "prune", "--session-store", "elsewhere"][..],
            scope,
        ]
        .concat();
        let output = ws.noko(&args);
        let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
        assert_eq!(output.status.code(), Some(2), "{stderr}");
        assert!(
            stderr.contains("session prune does not accept --scope")
                && stderr.contains("--session-store DIR"),
            "{stderr}"
        );
    }
    assert_eq!(sessions(&explicit), 1);
}

#[test]
fn help_describes_artifact_ownership() {
    let ws = Workspace::new();
    for (args, expected) in [
        (
            &["session", "prune", "--help"][..],
            ["skippedArtifacts", "--scope is not accepted"],
        ),
        (
            &["gc", "--help"],
            ["only that store", "--scope user|project"],
        ),
        (
            &["gc", "--dry-run", "--help"],
            ["only that store", "--scope user|project"],
        ),
    ] {
        let output = ws.noko(args);
        let help = String::from_utf8_lossy(&output.stdout).into_owned();
        for text in expected {
            assert!(help.contains(text), "{args:?}: {help}");
        }
    }
}
