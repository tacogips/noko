//! Execution-owned native state directories.

use std::{
    fs::{self, File, OpenOptions},
    path::{Path, PathBuf},
    sync::Arc,
};

use noko_session::{ExecutionId, SessionId};

use super::{NativeLifecycle, NativeStateLease};

struct StateDirectory {
    path: PathBuf,
    // Keep the advisory lock until after directory removal. A sweeper must
    // acquire the same lock before deciding whether an owner is abandoned.
    _lock: File,
}

impl Drop for StateDirectory {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

/// Create a private, locked state directory and bind it to one execution.
///
/// The returned path is usable while the lease or its lifecycle retains it.
/// The owner marker is published only after the lock is acquired.
pub fn create_native_state_lease(
    base: &Path,
    session: &SessionId,
    execution: &ExecutionId,
    lifecycle: Arc<NativeLifecycle>,
) -> Result<(PathBuf, NativeStateLease), String> {
    noko_fsafe::ensure_private_dir(base, &Default::default()).map_err(|e| e.to_string())?;
    let base = base.canonicalize().map_err(|e| e.to_string())?;
    let path = base.join(format!("run-{}", uuid::Uuid::new_v4()));
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(&path).map_err(|e| e.to_string())?;
    let result = (|| -> Result<_, String> {
        // Lock before publishing the marker: a sweeper can observe the new
        // directory at any point, but must never mistake an active owner for
        // an abandoned one once the marker becomes visible.
        let lock = OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .open(path.join("owner.lock"))
            .map_err(|e| e.to_string())?;
        lock.try_lock().map_err(|e| e.to_string())?;
        for name in ["home", "tmp"] {
            noko_fsafe::ensure_private_dir(&path.join(name), &Default::default())
                .map_err(|e| e.to_string())?;
        }
        let mut marker = serde_json::json!({
            "sessionId": session.as_str(), "executionId": execution.as_str()
        });
        marker.sort_all_objects();
        let marker = serde_json::to_vec(&marker).map_err(|e| e.to_string())?;
        noko_fsafe::write_private(&path.join("owner.json"), &marker).map_err(|e| e.to_string())?;
        Ok(StateDirectory {
            path: path.clone(),
            _lock: lock,
        })
    })();
    let resource = match result {
        Ok(resource) => resource,
        Err(error) => {
            let _ = fs::remove_dir_all(&path);
            return Err(error);
        }
    };
    Ok((
        path,
        NativeStateLease::new(execution.clone(), lifecycle, resource),
    ))
}

/// Remove abandoned state only after acquiring its owner's advisory lock.
///
/// `reclaimable` must return true only for a terminal or absent session. A
/// store error aborts the sweep without removing the affected directory.
/// Legacy directories without a valid lock and owner marker are left untouched:
/// their owner cannot be verified, so their age alone is not safe evidence that
/// they are abandoned.
pub fn sweep_native_state(
    base: &Path,
    mut reclaimable: impl FnMut(&SessionId) -> Result<bool, String>,
) -> Result<usize, String> {
    let entries = match fs::read_dir(base) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(0),
        Err(error) => return Err(error.to_string()),
    };
    let mut removed = 0;
    for entry in entries {
        let entry = match entry {
            Ok(entry) => entry,
            Err(error) => {
                eprintln!("skipping native state entry: {error}");
                continue;
            }
        };
        if !entry.file_name().to_string_lossy().starts_with("run-")
            || !entry.file_type().is_ok_and(|kind| kind.is_dir())
        {
            continue;
        }
        let path = entry.path();
        let lock_path = path.join("owner.lock");
        if !fs::symlink_metadata(&lock_path).is_ok_and(|m| m.file_type().is_file()) {
            continue;
        }
        let Ok(lock) = OpenOptions::new().read(true).write(true).open(lock_path) else {
            continue;
        };
        if lock.try_lock().is_err() {
            continue;
        }
        let marker_path = path.join("owner.json");
        if !fs::symlink_metadata(&marker_path).is_ok_and(|m| m.file_type().is_file()) {
            continue;
        }
        let Ok(bytes) = fs::read(marker_path) else {
            continue;
        };
        let Ok(marker) = serde_json::from_slice::<serde_json::Value>(&bytes) else {
            continue;
        };
        let Some(session) = marker
            .get("sessionId")
            .and_then(|v| v.as_str())
            .and_then(|v| SessionId::new(v).ok())
        else {
            continue;
        };
        if !marker
            .get("executionId")
            .and_then(|v| v.as_str())
            .is_some_and(|v| ExecutionId::new(v).is_ok())
        {
            continue;
        }
        if reclaimable(&session)? {
            match fs::remove_dir_all(&path) {
                Ok(()) => removed += 1,
                Err(error) => eprintln!(
                    "skipping native state cleanup for {}: {error}",
                    path.display()
                ),
            }
        }
    }
    Ok(removed)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lease_publishes_owner_and_holds_lock_until_terminal() {
        let base = tempfile::tempdir().unwrap();
        let base_path = base.path().canonicalize().unwrap().join("native-state");
        let session = SessionId::new("session-1").unwrap();
        let execution = ExecutionId::new("execution-1").unwrap();
        let lifecycle = Arc::new(NativeLifecycle::default());
        let (path, mut lease) =
            create_native_state_lease(&base_path, &session, &execution, lifecycle).unwrap();
        assert_eq!(
            fs::read(path.join("owner.json")).unwrap().as_slice(),
            &br#"{"executionId":"execution-1","sessionId":"session-1"}"#[..]
        );
        let marker: serde_json::Value =
            serde_json::from_slice(&fs::read(path.join("owner.json")).unwrap()).unwrap();
        assert_eq!(marker["sessionId"], session.as_str());
        assert_eq!(marker["executionId"], execution.as_str());
        assert!(path.join("home").is_dir());
        assert!(path.join("tmp").is_dir());
        let other = OpenOptions::new()
            .read(true)
            .write(true)
            .open(path.join("owner.lock"))
            .unwrap();
        assert!(other.try_lock().is_err());
        lease.mark_terminal();
        drop(lease);
        assert!(!path.exists());
    }

    #[test]
    fn sweep_reclaims_only_unlocked_terminal_or_unknown_owners() {
        let base = tempfile::tempdir().unwrap();
        let make = |name: &str| {
            let path = base.path().join(format!("run-{name}"));
            fs::create_dir(&path).unwrap();
            fs::write(path.join("owner.lock"), b"").unwrap();
            fs::write(
                path.join("owner.json"),
                format!(r#"{{"sessionId":"{name}","executionId":"execution"}}"#),
            )
            .unwrap();
            path
        };
        let terminal = make("terminal");
        let unknown = make("unknown");
        let live = make("live");
        let locked = make("locked");
        let lock = OpenOptions::new()
            .read(true)
            .write(true)
            .open(locked.join("owner.lock"))
            .unwrap();
        lock.try_lock().unwrap();
        let malformed = make("malformed");
        fs::write(malformed.join("owner.json"), b"invalid").unwrap();
        let legacy = base.path().join("run-legacy");
        fs::create_dir(&legacy).unwrap();
        let count = sweep_native_state(base.path(), |id| Ok(id.as_str() != "live")).unwrap();
        assert_eq!(count, 2);
        assert!(!terminal.exists());
        assert!(!unknown.exists());
        assert!(live.exists());
        assert!(locked.exists());
        assert!(malformed.exists());
        assert!(legacy.exists());
    }
}
