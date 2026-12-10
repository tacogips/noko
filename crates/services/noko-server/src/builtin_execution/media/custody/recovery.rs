//! Journaled recovery of speech publications under a process-shared lock.
#[cfg(test)]
use super::verify_reference;
use super::{Binding, Cache, MediaArtifactReference, fingerprint, root_matches};
use serde::{Deserialize, Serialize};
#[cfg(unix)]
use std::os::fd::AsFd;
use std::path::Path;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Journal {
    scope: String,
    binding: Binding,
}

pub(super) fn lock(cache: &Cache) -> Result<noko_flock::LockFile, ()> {
    if !cache.admitted() {
        return Err(());
    }
    #[cfg(unix)]
    let lock = {
        // Concurrent first creation can transiently report NotFound on Darwin.
        let mut retries = 0;
        loop {
            match noko_flock::LockFile::open_at(cache.root.as_fd(), "media-custody.lock") {
                Ok(lock) => break lock,
                Err(noko_flock::FlockError::Io(error))
                    if error.kind() == std::io::ErrorKind::NotFound && retries < 3 =>
                {
                    retries += 1;
                    std::thread::yield_now();
                }
                Err(_) => return Err(()),
            }
        }
    };
    #[cfg(not(unix))]
    let lock =
        noko_flock::LockFile::open(&cache.path.join("media-custody.lock")).map_err(|_| ())?;
    lock.lock(noko_flock::LockMode::Exclusive).map_err(|_| ())?;
    if !cache.admitted() {
        return Err(());
    }
    Ok(lock)
}

pub(super) fn start(
    cache: &Cache,
    identity: &serde_json::Value,
    reference: &MediaArtifactReference,
) -> Result<String, ()> {
    let name = format!("media-attempt-{}.json", uuid::Uuid::new_v4());
    let journal = Journal {
        scope: cache.scope.clone(),
        binding: Binding {
            identity: identity.clone(),
            reference: reference.clone(),
            expires_at: None,
        },
    };
    let bytes = serde_json::to_vec(&journal).map_err(|_| ())?;
    cache
        .root
        .write_atomic_without_acl(&name, &bytes, 0o600)
        .map_err(|_| ())?;
    Ok(name)
}

fn remove_if_present(root: &noko_fsafe::Root, name: &str) -> Result<(), ()> {
    match root.unlink_at(name) {
        Ok(()) => Ok(()),
        Err(noko_fsafe::FsafeError::Io { source, .. })
            if source.kind() == std::io::ErrorKind::NotFound =>
        {
            Ok(())
        }
        Err(_) => Err(()),
    }
}

pub(super) fn reconcile(
    cache: &Cache,
    root_path: &Path,
    root: &noko_fsafe::Root,
) -> Result<(), ()> {
    if !cache.admitted() || !root_matches(root_path, root) {
        return Err(());
    }
    for entry in std::fs::read_dir(&cache.path).map_err(|_| ())? {
        let entry = entry.map_err(|_| ())?;
        let Some(name) = entry.file_name().to_str().map(str::to_owned) else {
            continue;
        };
        let Some(id) = name
            .strip_prefix("media-attempt-")
            .and_then(|n| n.strip_suffix(".json"))
        else {
            continue;
        };
        if uuid::Uuid::parse_str(id).is_err() {
            continue;
        }
        // An unreadable journal cannot safely identify files to clean up. Keep it
        // for inspection without denying unrelated requests.
        let Ok(bytes) = cache.root.read_file(&name, 16384) else {
            continue;
        };
        let Ok(journal) = serde_json::from_slice::<Journal>(&bytes) else {
            continue;
        };
        if journal.scope != cache.scope {
            continue;
        }
        let reference = &journal.binding.reference;
        if reference.file_path.parent() != Some(root_path) {
            continue;
        }
        let Some(file) = reference.file_path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        let Some((id, ext)) = file.strip_prefix("tts-").and_then(|s| s.rsplit_once('.')) else {
            continue;
        };
        if uuid::Uuid::parse_str(id).is_err() {
            continue;
        }
        if ext != reference.format
            || !matches!(ext, "wav" | "mp3" | "flac" | "opus" | "aac")
            || fingerprint(&journal.binding.identity) != reference.fingerprint
        {
            continue;
        }
        let value = cache
            .store
            .get(&journal.scope, &reference.fingerprint, 8192)
            .map_err(|_| ())?;
        let committed = match value {
            None => false,
            Some(value) => {
                let bound: Binding = serde_json::from_value(value).map_err(|_| ())?;
                if bound.identity != journal.binding.identity
                    || bound.reference.fingerprint != reference.fingerprint
                {
                    continue;
                }
                // The catalog establishes the commit outcome. Artifact integrity
                // is checked by lookup for this identity, not for every request.
                bound.reference == *reference
            }
        };
        remove_if_present(root, &format!(".{file}"))?;
        remove_if_present(root, &format!(".{file}.quarantine"))?;
        if !committed {
            remove_if_present(root, &format!("{file}.manifest"))?;
            remove_if_present(root, file)?;
        }
        remove_if_present(&cache.root, &name)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::builtin_execution::media::custody::publish;
    use tokio_util::sync::CancellationToken;

    #[test]
    fn reopen_reconciles_uncommitted_and_verified_committed_candidates() {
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
        let state = state.canonicalize().unwrap();
        let output = output.canonicalize().unwrap();
        let root = noko_fsafe::Root::open(&output, true, None).unwrap();
        let cache = Cache::new(&state, "workflow".into()).unwrap();
        let identity = serde_json::json!({"request":"one"});
        let (reference, _) = publish(
            &cache,
            &output,
            &root,
            &identity,
            "wav",
            b"RIFF....WAVE",
            &CancellationToken::new(),
        )
        .unwrap();
        start(&cache, &identity, &reference).unwrap();
        let mut abandoned = reference.clone();
        abandoned.file_path = output.join(format!("tts-{}.wav", uuid::Uuid::new_v4()));
        start(&cache, &identity, &abandoned).unwrap();
        let abandoned_name = abandoned.file_path.file_name().unwrap().to_str().unwrap();
        std::fs::write(&abandoned.file_path, b"uncommitted").unwrap();
        std::fs::write(
            output.join(format!(".{abandoned_name}.quarantine")),
            b"attempt",
        )
        .unwrap();
        drop(cache);
        let reopened = Cache::new(&state, "workflow".into()).unwrap();
        let _guard = lock(&reopened).unwrap();
        reconcile(&reopened, &output, &root).unwrap();
        assert!(reference.file_path.exists());
        assert!(!abandoned.file_path.exists());
        assert!(
            !output
                .join(format!(".{abandoned_name}.quarantine"))
                .exists()
        );
    }

    #[test]
    fn damaged_committed_candidate_does_not_block_other_identities() {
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
        let state = state.canonicalize().unwrap();
        let output = output.canonicalize().unwrap();
        let root = noko_fsafe::Root::open(&output, true, None).unwrap();
        let cache = Cache::new(&state, "workflow".into()).unwrap();
        let identity = serde_json::json!({"request":"one"});
        let (reference, _) = publish(
            &cache,
            &output,
            &root,
            &identity,
            "wav",
            b"RIFF....WAVE",
            &CancellationToken::new(),
        )
        .unwrap();
        start(&cache, &identity, &reference).unwrap();
        std::fs::remove_file(&reference.file_path).unwrap();
        std::fs::write(state.join("media-attempt-invalid.json"), b"invalid").unwrap();
        let other = serde_json::json!({"request":"other"});
        assert!(
            super::super::lookup(&cache, &output, &root, &other)
                .unwrap()
                .is_none()
        );
        assert!(
            publish(
                &cache,
                &output,
                &root,
                &other,
                "wav",
                b"RIFF....WAVE",
                &CancellationToken::new(),
            )
            .is_some()
        );
        // The existing catalog API has no conditional removal; the damaged
        // identity remains fail-closed until that authority supports replacement.
        assert!(super::super::lookup(&cache, &output, &root, &identity).is_err());
        assert!(!reference.file_path.exists());
    }
}

#[cfg(test)]
#[path = "../../../../tests/media_durability/recovery.rs"]
mod cross_process_tests;
