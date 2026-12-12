//! Bounded media custody backed by a private host-owned binding authority.
#[path = "batch.rs"]
#[allow(dead_code)]
pub(super) mod batch;
mod lifecycle;
mod recovery;
use super::valid_magic;
use serde::{Deserialize, Serialize};
use std::{
    path::{Path, PathBuf},
    sync::Arc,
};

const MAX_BYTES: u64 = 25_000_000;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MediaArtifactReference {
    pub file_path: PathBuf,
    pub mime_type: String,
    pub byte_length: u64,
    pub sha256: String,
    pub format: String,
    pub role: String,
    pub fingerprint: String,
}

fn digest(bytes: &[u8]) -> String {
    ring::digest::digest(&ring::digest::SHA256, bytes)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

pub(super) fn fingerprint(value: &serde_json::Value) -> String {
    let mut value = value.clone();
    value.sort_all_objects();
    digest(value.to_string().as_bytes())
}

pub(crate) struct Cache {
    store: noko_memory::cache::BindingStore,
    scope: String,
    path: PathBuf,
    root: noko_fsafe::Root,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Binding {
    identity: serde_json::Value,
    reference: MediaArtifactReference,
    #[serde(default)]
    expires_at: Option<u64>,
}

impl Cache {
    pub(crate) fn new(root: &Path, scope: String) -> Result<Self, ()> {
        let pinned = noko_fsafe::Root::open(root, true, None).map_err(|_| ())?;
        Ok(Self {
            store: noko_memory::cache::BindingStore::new(root, pinned.identity()),
            scope,
            path: root.to_owned(),
            root: pinned,
        })
    }
    fn admitted(&self) -> bool {
        // Legacy pathname-open databases are never silently ignored or migrated.
        // Preserve them for an explicit, trusted migration before use.
        ["media-bindings.sqlite", "media-bindings.sqlite-journal", "media-bindings.sqlite-wal", "media-bindings.sqlite-shm"]
            .iter().all(|name| matches!(std::fs::symlink_metadata(self.path.join(name)), Err(ref e) if e.kind() == std::io::ErrorKind::NotFound))
            && crate::configuration::ConfigurationStore::open(&self.path).is_ok()
            && root_matches(&self.path, &self.root)
    }
}

fn root_matches(path: &Path, root: &noko_fsafe::Root) -> bool {
    root.require_identity().is_ok()
        && noko_fsafe::Root::open(path, true, None)
            .is_ok_and(|current| current.identity() == root.identity())
}

/// Verify a host-trusted reference against the pinned root and current bytes.
pub(crate) fn verify_reference(
    root_path: &Path,
    root: &noko_fsafe::Root,
    reference: &MediaArtifactReference,
) -> bool {
    if reference.file_path.parent() != Some(root_path) || !root_matches(root_path, root) {
        return false;
    }
    if root_path.canonicalize().ok().as_deref() != Some(root_path)
        || reference.role != "speech"
        || reference.byte_length == 0
        || reference.byte_length > MAX_BYTES
        || reference.sha256.len() != 64
        || reference.fingerprint.len() != 64
    {
        return false;
    }
    let mime = match reference.format.as_str() {
        "mp3" => "audio/mpeg",
        "wav" => "audio/wav",
        "flac" => "audio/flac",
        "opus" => "audio/ogg",
        "aac" => "audio/aac",
        _ => return false,
    };
    if reference.mime_type != mime {
        return false;
    }
    let Some(name) = reference.file_path.file_name().and_then(|n| n.to_str()) else {
        return false;
    };
    let Ok(manifest) = root.read_file(&format!("{name}.manifest"), 4096) else {
        return false;
    };
    if serde_json::from_slice::<MediaArtifactReference>(&manifest)
        .ok()
        .as_ref()
        != Some(reference)
    {
        return false;
    }
    let Ok(bytes) = root.read_file(name, MAX_BYTES) else {
        return false;
    };
    bytes.len() as u64 == reference.byte_length
        && digest(&bytes) == reference.sha256
        && valid_magic(&reference.format, &bytes)
}

pub(super) fn lookup(
    cache: &Cache,
    root_path: &Path,
    root: &noko_fsafe::Root,
    identity: &serde_json::Value,
) -> Result<Option<MediaArtifactReference>, ()> {
    let _lock = recovery::lock(cache)?;
    recovery::reconcile(cache, root_path, root)?;
    lifecycle::sweep_locked(cache, root_path, root, lifecycle::now()?)?;
    lookup_locked(cache, root_path, root, identity)
}

/// Run custody reconciliation and lock acquisition outside async executor threads.
pub(super) async fn lookup_async(
    cache: Arc<Cache>,
    root_path: PathBuf,
    root: Arc<noko_fsafe::Root>,
    identity: serde_json::Value,
) -> Result<Option<MediaArtifactReference>, ()> {
    tokio::task::spawn_blocking(move || lookup(&cache, &root_path, &root, &identity))
        .await
        .map_err(|_| ())?
}

fn lookup_locked(
    cache: &Cache,
    root_path: &Path,
    root: &noko_fsafe::Root,
    identity: &serde_json::Value,
) -> Result<Option<MediaArtifactReference>, ()> {
    if !cache.admitted() {
        return Err(());
    }
    let key = fingerprint(identity);
    let Some(value) = cache.store.get(&cache.scope, &key, 8192).map_err(|_| ())? else {
        return Ok(None);
    };
    let binding: Binding = serde_json::from_value(value).map_err(|_| ())?;
    if binding
        .expires_at
        .is_some_and(|expiry| lifecycle::now().map_or(true, |now| now > expiry))
        || binding.identity != *identity
        || binding.reference.fingerprint != key
        || !verify_reference(root_path, root, &binding.reference)
    {
        return Err(());
    }
    Ok(Some(binding.reference))
}

pub(super) fn publish(
    cache: &Cache,
    root_path: &Path,
    root: &noko_fsafe::Root,
    identity: &serde_json::Value,
    format: &str,
    bytes: &[u8],
    cancel: &tokio_util::sync::CancellationToken,
) -> Option<(MediaArtifactReference, bool)> {
    publish_with_expiry(
        cache, root_path, root, identity, format, bytes, cancel, None,
    )
}

pub(super) async fn publish_async(
    cache: Arc<Cache>,
    root_path: PathBuf,
    root: Arc<noko_fsafe::Root>,
    identity: serde_json::Value,
    format: String,
    bytes: Vec<u8>,
    cancel: tokio_util::sync::CancellationToken,
) -> Option<(MediaArtifactReference, bool)> {
    struct CancelOnDrop(tokio_util::sync::CancellationToken);
    impl Drop for CancelOnDrop {
        fn drop(&mut self) {
            self.0.cancel();
        }
    }
    let cancel = cancel.child_token();
    let _guard = CancelOnDrop(cancel.clone());
    tokio::task::spawn_blocking(move || {
        publish(
            &cache, &root_path, &root, &identity, &format, &bytes, &cancel,
        )
    })
    .await
    .ok()
    .flatten()
}

#[allow(clippy::too_many_arguments)]
fn publish_with_expiry(
    cache: &Cache,
    root_path: &Path,
    root: &noko_fsafe::Root,
    identity: &serde_json::Value,
    format: &str,
    bytes: &[u8],
    cancel: &tokio_util::sync::CancellationToken,
    expires_at: Option<u64>,
) -> Option<(MediaArtifactReference, bool)> {
    let _lock = recovery::lock(cache).ok()?;
    recovery::reconcile(cache, root_path, root).ok()?;
    lifecycle::sweep_locked(cache, root_path, root, lifecycle::now().ok()?).ok()?;
    let fingerprint = fingerprint(identity);
    if cancel.is_cancelled() || !cache.admitted() || !root_matches(root_path, root) {
        return None;
    }
    if let Some(reference) = lookup_locked(cache, root_path, root, identity).ok()? {
        return (!cancel.is_cancelled()).then_some((reference, true));
    }
    let name = format!("tts-{}.{}", uuid::Uuid::new_v4(), format);
    let mime = match format {
        "mp3" => "audio/mpeg",
        "wav" => "audio/wav",
        "flac" => "audio/flac",
        "opus" => "audio/ogg",
        "aac" => "audio/aac",
        _ => return None,
    };
    let reference = MediaArtifactReference {
        file_path: root_path.join(&name),
        mime_type: mime.into(),
        byte_length: bytes.len() as u64,
        sha256: digest(bytes),
        format: format.into(),
        role: "speech".into(),
        fingerprint: fingerprint.clone(),
    };
    let temp = format!(".{name}");
    let manifest_name = format!("{name}.manifest");
    let manifest = serde_json::to_vec(&reference).ok()?;
    let journal = recovery::start(cache, identity, &reference).ok()?;
    if root.write_atomic_without_acl(&temp, bytes, 0o600).is_err() {
        // A failed write can have crossed its rename boundary. This name is
        // unique to this publication, so cleanup cannot remove another writer.
        let _ = root.unlink_at(&temp);
        return None;
    }
    // The atomic write's AfterRename hook is a fault boundary after the
    // attempt file exists and before it can become a published artifact.
    if cancel.is_cancelled() {
        let quarantine = format!("{temp}.quarantine");
        let _ = root.rename_exclusive(&temp, &quarantine);
        return None;
    }
    if root.rename_exclusive(&temp, &name).is_err() {
        let _ = root.unlink_at(&temp);
        return None;
    }
    if cancel.is_cancelled()
        || root
            .write_atomic_without_acl(&manifest_name, &manifest, 0o600)
            .is_err()
        || cancel.is_cancelled()
    {
        let _ = root.unlink_at(&manifest_name);
        let _ = root.unlink_at(&name);
        return None;
    }
    if cancel.is_cancelled() || !cache.admitted() || !root_matches(root_path, root) {
        let _ = root.unlink_at(&manifest_name);
        let _ = root.unlink_at(&name);
        return None;
    }
    // Cancellation observed before CAS aborts and removes only this attempt's files.
    // Once the SQLite transaction commits, publication wins even if cancellation races it.
    if cancel.is_cancelled() {
        let _ = root.unlink_at(&manifest_name);
        let _ = root.unlink_at(&name);
        return None;
    }
    let Ok(value) = serde_json::to_value(Binding {
        identity: identity.clone(),
        reference: reference.clone(),
        expires_at,
    }) else {
        let _ = root.unlink_at(&manifest_name);
        let _ = root.unlink_at(&name);
        return None;
    };
    match cache
        .store
        .insert_if_absent(&cache.scope, &fingerprint, &value, 8192)
    {
        Ok(true) => {
            let _ = cache.root.unlink_at(&journal);
            Some((reference, false))
        }
        Ok(false) => {
            let _ = root.unlink_at(&manifest_name);
            let _ = root.unlink_at(&name);
            let _ = cache.root.unlink_at(&journal);
            lookup_locked(cache, root_path, root, identity)
                .ok()
                .flatten()
                .map(|r| (r, true))
        }
        // A commit error can leave the transaction outcome uncertain. Retain the
        // candidate so a committed binding never points to files we removed.
        Err(_) => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    #[test]
    fn fingerprint_uses_feature_off_object_order() {
        let value: serde_json::Value =
            serde_json::from_str(r#"{"z":3,"a":{"z":1,"b":2}}"#).unwrap();
        assert_eq!(
            fingerprint(&value),
            "b830d4414101ae0534a8e4a703676d1729fb1d0f20b36fd7f51e13ffa0a58acd"
        );
    }

    #[tokio::test(flavor = "current_thread")]
    async fn contended_custody_lookup_does_not_block_executor() {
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
        let cache =
            Arc::new(Cache::new(&state.canonicalize().unwrap(), "workflow".into()).unwrap());
        let output = output.canonicalize().unwrap();
        let root = Arc::new(noko_fsafe::Root::open(&output, true, None).unwrap());
        let lock = recovery::lock(&cache).unwrap();
        let task = tokio::spawn(lookup_async(cache, output, root, serde_json::json!({})));
        tokio::time::sleep(std::time::Duration::from_millis(30)).await;
        assert!(!task.is_finished());
        drop(lock);
        assert!(
            tokio::time::timeout(std::time::Duration::from_secs(5), task)
                .await
                .is_ok()
        );
    }

    struct CancelAfterAttempt(tokio_util::sync::CancellationToken);
    impl noko_fsafe::FaultHooks for CancelAfterAttempt {
        fn at(
            &self,
            point: noko_fsafe::FaultPoint,
            path: &str,
        ) -> Result<(), noko_fsafe::FsafeError> {
            if point == noko_fsafe::FaultPoint::AfterRename && path.starts_with(".tts-") {
                self.0.cancel();
            }
            Ok(())
        }
    }

    #[test]
    fn cancellation_after_attempt_write_quarantines_uncommitted_file() {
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
        let cancel = tokio_util::sync::CancellationToken::new();
        let root = noko_fsafe::Root::open(
            &output,
            true,
            Some(Arc::new(CancelAfterAttempt(cancel.clone()))),
        )
        .unwrap();
        let cache = Cache::new(&state, "workflow".into()).unwrap();
        let identity = serde_json::json!({"request":"synthetic"});
        assert!(
            publish(
                &cache,
                &output,
                &root,
                &identity,
                "wav",
                b"RIFF....WAVE",
                &cancel
            )
            .is_none()
        );
        let entries: Vec<_> = std::fs::read_dir(&output)
            .unwrap()
            .map(|e| e.unwrap().file_name().into_string().unwrap())
            .collect();
        assert_eq!(entries.len(), 1);
        assert!(entries[0].starts_with(".tts-") && entries[0].ends_with(".quarantine"));
        assert_eq!(
            std::fs::read(output.join(&entries[0])).unwrap(),
            b"RIFF....WAVE"
        );
        drop(cache);
        let reopened = Cache::new(&state, "workflow".into()).unwrap();
        assert!(
            lookup(&reopened, &output, &root, &identity)
                .unwrap()
                .is_none()
        );
        assert_eq!(std::fs::read_dir(&output).unwrap().count(), 0);
    }

    #[test]
    fn independent_authorities_compete_and_reopen_fail_closed_on_tamper() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path().join("state");
        let output = temp.path().join("output");
        std::fs::create_dir(&state).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&state, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        std::fs::create_dir(&output).unwrap();
        let state = state.canonicalize().unwrap();
        let output = output.canonicalize().unwrap();
        let root = Arc::new(noko_fsafe::Root::open(&output, true, None).unwrap());
        let barrier = Arc::new(std::sync::Barrier::new(2));
        let threads: Vec<_> = (0..2)
            .map(|_| {
                let state = state.clone();
                let output = output.clone();
                let root = root.clone();
                let barrier = barrier.clone();
                std::thread::spawn(move || {
                    let cache = Cache::new(&state, "workflow".into()).unwrap();
                    let identity = serde_json::json!({"workflow":"flow", "request":"synthetic"});
                    barrier.wait();
                    publish(
                        &cache,
                        &output,
                        &root,
                        &identity,
                        "wav",
                        b"RIFF....WAVE",
                        &tokio_util::sync::CancellationToken::new(),
                    )
                })
            })
            .collect();
        let mut results = threads.into_iter().map(|t| t.join().unwrap());
        let first = results.next().unwrap();
        let second = results.next().unwrap();
        let (first, second) = (first.unwrap(), second.unwrap());
        assert_eq!(first.0, second.0);
        assert_ne!(first.1, second.1);
        let cache = Cache::new(&state, "workflow".into()).unwrap();
        let identity = serde_json::json!({"workflow":"flow", "request":"synthetic"});
        assert_eq!(
            lookup(&cache, &output, &root, &identity).unwrap(),
            Some(first.0.clone())
        );
        std::fs::write(&first.0.file_path, b"RIFF....WAVEtampered").unwrap();
        assert!(lookup(&cache, &output, &root, &identity).is_err());
        assert!(
            publish(
                &cache,
                &output,
                &root,
                &identity,
                "wav",
                b"RIFF....WAVE",
                &tokio_util::sync::CancellationToken::new()
            )
            .is_none()
        );
        let foreign = Cache::new(&state, "other".into()).unwrap();
        assert!(
            lookup(&foreign, &output, &root, &identity)
                .unwrap()
                .is_none()
        );
    }
    #[test]
    fn authority_root_replacement_and_legacy_database_fail_closed() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let state = base.join("state");
        let old = base.join("old");
        std::fs::create_dir(&state).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&state, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let cache = Cache::new(&state, "owner".into()).unwrap();
        std::fs::rename(&state, &old).unwrap();
        std::fs::create_dir(&state).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&state, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        assert!(!cache.admitted());
        assert!(cache.store.get("owner", "key", 8192).is_err());
        let legacy = state.join("media-bindings.sqlite");
        std::fs::write(&legacy, b"existing records").unwrap();
        let reopened = Cache::new(&state, "owner".into()).unwrap();
        assert!(!reopened.admitted());
        assert!(reopened.store.get("owner", "key", 8192).is_err());
        assert_eq!(std::fs::read(&legacy).unwrap(), b"existing records");
        assert!(!state.join("media-bindings.cache.sqlite").exists());
    }

    struct FailAfterRename(bool);
    impl noko_fsafe::FaultHooks for FailAfterRename {
        fn at(
            &self,
            point: noko_fsafe::FaultPoint,
            path: &str,
        ) -> Result<(), noko_fsafe::FsafeError> {
            if point == noko_fsafe::FaultPoint::AfterRename && path.ends_with(".manifest") == self.0
            {
                return Err(noko_fsafe::FsafeError::FaultInjected(point, path.into()));
            }
            Ok(())
        }
    }

    #[test]
    fn canceled_and_failed_publications_clean_only_their_files() {
        for failure in [None, Some(false), Some(true)] {
            let temp = tempfile::tempdir().unwrap();
            let base = temp.path().canonicalize().unwrap();
            let state = base.join("state");
            std::fs::create_dir(&state).unwrap();
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&state, std::fs::Permissions::from_mode(0o700)).unwrap();
            }
            let output = base.join("output");
            std::fs::create_dir(&output).unwrap();
            std::fs::write(output.join("unrelated"), b"keep").unwrap();
            let hooks =
                failure.map(|v| Arc::new(FailAfterRename(v)) as Arc<dyn noko_fsafe::FaultHooks>);
            let root = noko_fsafe::Root::open(&output, true, hooks).unwrap();
            let cache = Cache::new(&state, "workflow".into()).unwrap();
            let cancel = tokio_util::sync::CancellationToken::new();
            if failure.is_none() {
                cancel.cancel();
            }
            assert!(
                publish(
                    &cache,
                    &output,
                    &root,
                    &serde_json::json!({"request":"synthetic"}),
                    "wav",
                    b"RIFF....WAVE",
                    &cancel
                )
                .is_none()
            );
            let entries: Vec<_> = std::fs::read_dir(&output)
                .unwrap()
                .map(|entry| entry.unwrap().file_name())
                .collect();
            assert_eq!(entries, vec![std::ffi::OsString::from("unrelated")]);
        }
    }

    #[test]
    fn changed_manifest_is_rejected_after_reopen() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let state = base.join("state");
        std::fs::create_dir(&state).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&state, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let output = base.join("output");
        std::fs::create_dir(&output).unwrap();
        let root = noko_fsafe::Root::open(&output, true, None).unwrap();
        let cache = Cache::new(&state, "workflow".into()).unwrap();
        let identity = serde_json::json!({"request":"synthetic"});
        let (reference, _) = publish(
            &cache,
            &output,
            &root,
            &identity,
            "wav",
            b"RIFF....WAVE",
            &tokio_util::sync::CancellationToken::new(),
        )
        .unwrap();
        std::fs::write(format!("{}.manifest", reference.file_path.display()), b"{}").unwrap();
        let reopened = Cache::new(&state, "workflow".into()).unwrap();
        assert!(lookup(&reopened, &output, &root, &identity).is_err());
    }
}
