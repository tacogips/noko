//! Retention and playback leases, serialized with publication and recovery.
use super::{Binding, Cache, MediaArtifactReference, recovery, root_matches, verify_reference};
use std::{
    collections::HashMap,
    path::Path,
    sync::{LazyLock, Mutex},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

const SWEEP_INTERVAL: Duration = Duration::from_secs(60);
type SweepKey = (u64, u64, String, u64, u64);
static LAST_SWEEPS: LazyLock<Mutex<HashMap<SweepKey, Instant>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

pub(super) fn now() -> Result<u64, ()> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .map_err(|_| ())
}

/// A lease holds the custody lock for its lifetime, preventing concurrent sweeps.
#[allow(dead_code)]
pub(super) struct PlaybackHandle {
    _lock: noko_flock::LockFile,
    reference: MediaArtifactReference,
    expires_at: u64,
}

#[allow(dead_code)]
impl PlaybackHandle {
    pub(super) fn resolve(&self) -> Result<&MediaArtifactReference, ()> {
        (now()? <= self.expires_at)
            .then_some(&self.reference)
            .ok_or(())
    }
}

#[allow(dead_code)]
pub(super) fn playback_handle(
    cache: &Cache,
    root_path: &Path,
    root: &noko_fsafe::Root,
    identity: &serde_json::Value,
) -> Result<Option<PlaybackHandle>, ()> {
    let lock = recovery::lock(cache)?;
    recovery::reconcile(cache, root_path, root)?;
    let now = now()?;
    sweep_locked(cache, root_path, root, now)?;
    let Some(reference) = super::lookup_locked(cache, root_path, root, identity)? else {
        return Ok(None);
    };
    let value = cache
        .store
        .get(&cache.scope, &reference.fingerprint, 8192)
        .map_err(|_| ())?
        .ok_or(())?;
    let binding: Binding = serde_json::from_value(value).map_err(|_| ())?;
    let expires_at = binding.expires_at.unwrap_or(u64::MAX);
    Ok(Some(PlaybackHandle {
        _lock: lock,
        reference,
        expires_at,
    }))
}

pub(super) fn sweep_locked(
    cache: &Cache,
    root_path: &Path,
    root: &noko_fsafe::Root,
    now: u64,
) -> Result<(), ()> {
    if !cache.admitted() || !root_matches(root_path, root) {
        return Err(());
    }
    let authority = cache.root.identity();
    let output = root.identity();
    let key = (
        authority.dev,
        authority.ino,
        cache.scope.clone(),
        output.dev,
        output.ino,
    );
    let current = Instant::now();
    {
        let mut recent = LAST_SWEEPS.lock().map_err(|_| ())?;
        recent.retain(|_, last| current.saturating_duration_since(*last) < SWEEP_INTERVAL);
        if recent.contains_key(&key) {
            return Ok(());
        }
        recent.insert(key.clone(), current);
    }
    let result = sweep_expired(cache, root_path, root, now);
    if result.is_err() {
        let mut recent = LAST_SWEEPS.lock().map_err(|_| ())?;
        if recent.get(&key) == Some(&current) {
            recent.remove(&key);
        }
    }
    result
}

fn sweep_expired(
    cache: &Cache,
    root_path: &Path,
    root: &noko_fsafe::Root,
    now: u64,
) -> Result<(), ()> {
    for entry in std::fs::read_dir(root_path).map_err(|_| ())? {
        let entry = entry.map_err(|_| ())?;
        let Some(name) = entry.file_name().to_str().map(str::to_owned) else {
            continue;
        };
        let Some(file) = name.strip_suffix(".manifest") else {
            continue;
        };
        let Some((id, ext)) = file.strip_prefix("tts-").and_then(|s| s.rsplit_once('.')) else {
            continue;
        };
        if uuid::Uuid::parse_str(id).is_err()
            || !matches!(ext, "wav" | "mp3" | "flac" | "opus" | "aac")
        {
            continue;
        }
        let Ok(bytes) = root.read_file(&name, 4096) else {
            continue;
        };
        let Ok(reference) = serde_json::from_slice::<MediaArtifactReference>(&bytes) else {
            continue;
        };
        if reference.file_path != root_path.join(file) || reference.format != ext {
            continue;
        }
        let Some(value) = cache
            .store
            .get(&cache.scope, &reference.fingerprint, 8192)
            .map_err(|_| ())?
        else {
            continue;
        };
        let Ok(binding) = serde_json::from_value::<Binding>(value) else {
            continue;
        };
        if binding.reference != reference
            || super::fingerprint(&binding.identity) != reference.fingerprint
            || !binding.expires_at.is_some_and(|expiry| now > expiry)
        {
            continue;
        }
        // Do not delete unverifiable files, even if metadata claims they expired.
        if !verify_reference(root_path, root, &reference) {
            continue;
        }
        remove_expired(&name, file, |path| root.unlink_at(path).map_err(|_| ()))?;
    }
    Ok(())
}

// If artifact deletion fails, its manifest has already been removed.
fn remove_expired(
    manifest: &str,
    artifact: &str,
    mut unlink: impl FnMut(&str) -> Result<(), ()>,
) -> Result<(), ()> {
    unlink(manifest)?;
    unlink(artifact)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio_util::sync::CancellationToken;

    #[test]
    fn artifact_unlink_failure_does_not_leave_manifest() {
        let dir = tempfile::tempdir().unwrap();
        let artifact = dir.path().join("artifact.wav");
        let manifest = dir.path().join("artifact.wav.manifest");
        std::fs::write(&artifact, b"audio").unwrap();
        std::fs::write(&manifest, b"manifest").unwrap();
        let result = remove_expired("artifact.wav.manifest", "artifact.wav", |name| {
            if name == "artifact.wav" {
                return Err(());
            }
            std::fs::remove_file(dir.path().join(name)).map_err(|_| ())
        });
        assert!(result.is_err());
        assert!(!manifest.exists());
        assert!(artifact.exists());
    }

    #[test]
    fn published_identity_remains_available_after_proposed_retention_period() {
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
        let identity = serde_json::json!({"request":"retention-not-ratified"});
        let cancel = CancellationToken::new();
        let (reference, cached) = super::super::publish(
            &cache,
            &output,
            &root,
            &identity,
            "wav",
            b"RIFF....WAVE",
            &cancel,
        )
        .unwrap();
        assert!(!cached);
        let value = cache
            .store
            .get(&cache.scope, &reference.fingerprint, 8192)
            .unwrap()
            .unwrap();
        let binding: Binding = serde_json::from_value(value).unwrap();
        assert_eq!(binding.expires_at, None);
        {
            let _lock = recovery::lock(&cache).unwrap();
            sweep_locked(
                &cache,
                &output,
                &root,
                now().unwrap() + 30 * 24 * 60 * 60 + 1,
            )
            .unwrap();
        }
        let (again, cached) = super::super::publish(
            &cache,
            &output,
            &root,
            &identity,
            "wav",
            b"RIFF....WAVE",
            &cancel,
        )
        .unwrap();
        assert!(cached);
        assert_eq!(again, reference);
    }

    #[test]
    fn expired_artifact_is_swept_and_cannot_be_resolved_for_playback() {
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
        let identity = serde_json::json!({"request":"expiry"});
        let expiry = now().unwrap() + 30 * 24 * 60 * 60;
        let (reference, _) = super::super::publish_with_expiry(
            &cache,
            &output,
            &root,
            &identity,
            "wav",
            b"RIFF....WAVE",
            &CancellationToken::new(),
            Some(expiry),
        )
        .unwrap();
        let handle = playback_handle(&cache, &output, &root, &identity)
            .unwrap()
            .unwrap();
        assert_eq!(handle.resolve().unwrap(), &reference);
        drop(handle);
        let _lock = recovery::lock(&cache).unwrap();
        let authority = cache.root.identity();
        let output_id = root.identity();
        let key = (
            authority.dev,
            authority.ino,
            cache.scope.clone(),
            output_id.dev,
            output_id.ino,
        );
        LAST_SWEEPS.lock().unwrap().remove(&key);
        sweep_locked(&cache, &output, &root, expiry - 1).unwrap();
        sweep_locked(&cache, &output, &root, expiry + 1).unwrap();
        assert!(
            reference.file_path.exists(),
            "recent sweep should be rate limited"
        );
        LAST_SWEEPS
            .lock()
            .unwrap()
            .insert(key, Instant::now() - SWEEP_INTERVAL);
        sweep_locked(&cache, &output, &root, expiry + 1).unwrap();
        assert!(!reference.file_path.exists());
        assert!(
            !output
                .join(format!(
                    "{}.manifest",
                    reference.file_path.file_name().unwrap().to_str().unwrap()
                ))
                .exists()
        );
        drop(_lock);
        assert!(playback_handle(&cache, &output, &root, &identity).is_err());
    }
}
