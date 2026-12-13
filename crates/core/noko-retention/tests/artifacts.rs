#![cfg(unix)]
mod test_db;
use noko_fsafe::Root;
use noko_retention::{
    artifacts::{
        ArtifactClaimError, OWNER_MARKER, SessionArtifacts, claim_session_artifacts,
        owning_store_roots,
    },
    exec_lock::SessionExecutionLockRegistry,
    executor::{RecoveryError, SecondaryCleanup, resume_pending},
    triggers::ensure_session_retention_tables,
};
use noko_sqlitex::turso::params;
use std::path::{Path, PathBuf};
use test_db::TestDb;

fn temp() -> (tempfile::TempDir, PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    (dir, root)
}

fn dir(path: &Path) -> PathBuf {
    std::fs::create_dir_all(path).unwrap();
    path.to_owned()
}

#[test]
fn claimed_directory_is_removed_only_for_its_owning_store() {
    let (_temp, base) = temp();
    let artifacts = base.join("artifacts");
    let owner = dir(&base.join("owner"));
    let other = dir(&base.join("other"));
    let claimed = claim_session_artifacts(&artifacts, "one", &owner).unwrap();
    assert!(claimed.join(OWNER_MARKER).is_file());
    assert_eq!(
        claim_session_artifacts(&artifacts, "one", &owner).unwrap(),
        claimed
    );
    assert!(matches!(
        claim_session_artifacts(&artifacts, "one", &other),
        Err(ArtifactClaimError::NotOwned(_))
    ));
    // Even a store that owns the root by layout must respect the marker.
    let foreign = SessionArtifacts::new(&other, artifacts.clone(), Some(artifacts.clone()));
    assert!(!foreign.cleanup("one"));
    assert!(foreign.retained("one"));
    assert_eq!(foreign.skipped()[0].reason, "artifactOwnedByAnotherStore");
    assert!(claimed.exists());
    assert!(SessionArtifacts::new(&owner, artifacts, None).cleanup("one"));
    assert!(!claimed.exists());
}

#[test]
fn existing_unmarked_directory_is_never_claimed() {
    let (_temp, base) = temp();
    let owner = dir(&base.join("owner"));
    let artifacts = base.join("artifacts");
    let existing = dir(&artifacts.join("one"));
    assert!(matches!(
        claim_session_artifacts(&artifacts, "one", &owner),
        Err(ArtifactClaimError::NotOwned(_))
    ));
    assert!(!existing.join(OWNER_MARKER).exists());
    assert!(matches!(
        claim_session_artifacts(&artifacts, "../one", &owner),
        Err(ArtifactClaimError::InvalidSession)
    ));
}

#[test]
fn cleanup_removes_only_the_owned_session_directory() {
    let (_temp, base) = temp();
    let session = dir(&base.join("session-one"));
    let other = dir(&base.join("session-two"));
    std::fs::write(session.join("artifact"), b"result").unwrap();
    let bound = SessionArtifacts::new(&base, base.clone(), Some(base.clone()));
    assert!(bound.cleanup("session-one"));
    assert!(!session.exists());
    assert!(other.exists());
    assert!(bound.cleanup("session-one"));
    assert!(!bound.cleanup("../session-two"));
    let unbound = SessionArtifacts::new(&base, base.clone(), None);
    assert!(!unbound.cleanup("session-two"));
    assert!(other.exists());
    assert_eq!(unbound.skipped()[0].reason, "artifactRootNotBoundToStore");
    assert!(unbound.cleanup("session-absent"));
}

#[test]
fn only_user_and_project_stores_own_a_layout() {
    let (_temp, home) = temp();
    let app = dir(&home.join(".noko/nokoapp"));
    let project = dir(&home.join("project"));
    let owned =
        |store: &Path, project: &Path| owning_store_roots(&dir(store), &app, &home, project);
    assert_eq!(
        owned(&app.join("sessions"), &project)
            .unwrap()
            .artifact_root,
        app.join("artifacts")
    );
    assert_eq!(
        owned(&project.join(".noko/sessions"), &project)
            .unwrap()
            .artifact_root,
        project.join(".noko/artifacts")
    );
    assert!(owned(&project.join("elsewhere"), &project).is_none());
    // The home directory is not a project.
    assert!(owned(&home.join(".noko/sessions"), &home).is_none());
}

/// Keeps `kept`; everything else is removed.
struct Keep(&'static str);
impl SecondaryCleanup for Keep {
    fn cleanup(&self, session_id: &str) -> Result<bool, RecoveryError> {
        Ok(session_id != self.0)
    }
    fn retained(&self, session_id: &str) -> bool {
        session_id == self.0
    }
}

#[test]
fn kept_and_other_root_tombstones_do_not_use_the_work_limit() {
    let (_temp, root) = temp();
    let database = root.join("runtime.db");
    let conn = TestDb::open(&database).unwrap();
    ensure_session_retention_tables(&conn).unwrap();
    for (id, artifacts) in [("a-other", "x"), ("b-kept", "a"), ("c-done", "a")] {
        conn.execute(
            "INSERT INTO session_retention_tombstones VALUES (?1,'w',?1,'t',?2,'m',10,1)",
            params![id, artifacts],
        )
        .unwrap();
    }
    let locks =
        SessionExecutionLockRegistry::new(Root::open(&root, false, None).unwrap(), &database);
    let report = resume_pending(&locks, "a", "m", 1, &Keep("b-kept")).unwrap();
    assert_eq!(
        (
            report.pending_roots_mismatch,
            report.retained,
            report.finalized,
            report.secondary_ownership_changed
        ),
        (1, 1, 1, 0)
    );
    let pending: i64 = conn
        .query_row(
            "SELECT count(*) FROM session_retention_tombstones WHERE cleanup_pending=1",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(pending, 2);
}
