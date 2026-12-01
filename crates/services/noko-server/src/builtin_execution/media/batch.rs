//! Atomic, authenticated publication for future multi-artifact media routes.
use super::{Cache, digest, fingerprint, root_matches};
use noko_fsafe::{FileKind, Identity, Root, SyncMode};
use serde::{Deserialize, Serialize};
use std::{collections::BTreeSet, path::Path};
use tokio_util::sync::CancellationToken;

#[cfg(test)]
thread_local! { static TEST_EFFECT: std::cell::Cell<u8> = const { std::cell::Cell::new(0) }; }

const MAX_ENTRIES: usize = 1000;
const MAX_MANIFEST: u64 = 1_048_576;
const MAX_ENTRY: u64 = 25_000_000;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(in super::super) struct BatchEntry {
    pub name: String,
    pub role: String,
    pub format: String,
    pub mime: String,
    pub bytes: u64,
    pub sha256: String,
    pub index: u32,
    pub start: Option<f64>,
    pub end: Option<f64>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(in super::super) struct BatchManifest {
    pub route: String,
    pub version: u32,
    pub fingerprint: String,
    pub entries: Vec<BatchEntry>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sampled: Option<usize>,
}

/// Outputs are already bounded and authenticated by their host-controlled producer.
pub(in super::super) struct BatchOutput<'a> {
    pub bytes: &'a [u8],
    pub start: Option<f64>,
    pub end: Option<f64>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Pointer {
    dir: String,
    manifest_sha256: String,
    entry_count: usize,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Binding {
    identity: serde_json::Value,
    batch: Pointer,
}

fn route_spec(route: &str) -> Option<(&'static str, &'static str, &'static str)> {
    match route {
        "audio-segments" => Some(("segment", "mp3", "audio/mpeg")),
        "video-frames" => Some(("frame", "jpeg", "image/jpeg")),
        _ => None,
    }
}
fn magic(format: &str, bytes: &[u8]) -> bool {
    match format {
        "mp3" => super::super::valid_magic(format, bytes),
        "jpeg" => bytes.starts_with(&[0xff, 0xd8]),
        _ => false,
    }
}
fn time_valid(entry: &BatchEntry) -> bool {
    entry.start.is_none_or(|n| n.is_finite() && n >= 0.0)
        && entry.end.is_none_or(|n| n.is_finite() && n >= 0.0)
        && match (entry.start, entry.end) {
            (Some(a), Some(b)) => a <= b,
            _ => true,
        }
}
fn valid_dir(dir: &str, route: &str) -> bool {
    dir.strip_prefix(&format!("{route}-"))
        .is_some_and(|id| uuid::Uuid::parse_str(id).is_ok() && id.len() == 36)
}

/// Authenticate the complete set, not just the caller-selected reference.
fn verify_batch(
    root_path: &Path,
    root: &Root,
    expected_fingerprint: &str,
    route: &str,
    pointer_dir: &str,
    manifest_hash: &str,
    count: usize,
) -> Result<BatchManifest, ()> {
    let (role, format, mime) = route_spec(route).ok_or(())?;
    if root_path.canonicalize().ok().as_deref() != Some(root_path)
        || !root_matches(root_path, root)
        || !valid_dir(pointer_dir, route)
        || count > MAX_ENTRIES
        || manifest_hash.len() != 64
    {
        return Err(());
    }
    let dir = root.open_dir(pointer_dir).map_err(|_| ())?;
    let dir_info = dir.stat_at("").map_err(|_| ())?.info;
    if dir_info.kind != FileKind::Directory
        || dir_info.uid != noko_fsafe::current_euid()
        || dir_info.mode & 0o777 != 0o700
        || dir.has_extended_acl().map_err(|_| ())?
    {
        return Err(());
    }
    let raw = dir
        .read_file("batch.manifest", MAX_MANIFEST)
        .map_err(|_| ())?;
    if digest(&raw) != manifest_hash {
        return Err(());
    }
    let manifest: BatchManifest = serde_json::from_slice(&raw).map_err(|_| ())?;
    if manifest.route != route
        || manifest.version != 1
        || manifest.fingerprint != expected_fingerprint
        || manifest.entries.len() != count
        || manifest.sampled.is_some_and(|n| n > 10_000 || n < count)
    {
        return Err(());
    }
    let mut expected = BTreeSet::from(["batch.manifest".to_owned()]);
    for (i, entry) in manifest.entries.iter().enumerate() {
        let audio = route == "audio-segments" && i == 0 && entry.role == "audio";
        let index = if route == "audio-segments"
            && manifest.entries.first().is_some_and(|e| e.role == "audio")
            && !audio
        {
            i - 1
        } else {
            i
        };
        let expected_name = if audio {
            "audio.mp3".to_owned()
        } else {
            format!("{role}-{index:04}.{format}")
        };
        if entry.name != expected_name
            || entry.index as usize != index
            || (!audio && entry.role != role)
            || entry.format != format
            || entry.mime != mime
            || entry.bytes == 0
            || entry.bytes > if audio { 96 * 1024 * 1024 } else { MAX_ENTRY }
            || entry.sha256.len() != 64
            || !time_valid(entry)
            || !expected.insert(entry.name.clone())
        {
            return Err(());
        }
        let info = dir.stat_at(&entry.name).map_err(|_| ())?.info;
        if info.kind != FileKind::Regular || info.nlink != 1 || info.size != entry.bytes {
            return Err(());
        }
        let data = dir
            .read_file_at_identity(&entry.name, entry.bytes, info.identity)
            .map_err(|_| ())?;
        if data.len() as u64 != entry.bytes
            || digest(&data) != entry.sha256
            || !magic(format, &data)
        {
            return Err(());
        }
    }
    let info = dir.stat_at("batch.manifest").map_err(|_| ())?.info;
    if info.kind != FileKind::Regular
        || info.nlink != 1
        || info.size != raw.len() as u64
        || dir
            .read_file_at_identity("batch.manifest", MAX_MANIFEST, info.identity)
            .map_err(|_| ())?
            != raw
        || dir
            .names_at("")
            .map_err(|_| ())?
            .into_iter()
            .collect::<BTreeSet<_>>()
            != expected
        || !root.stat_at(pointer_dir).is_ok_and(|s| {
            s.info.identity == dir_info.identity && s.info.kind == FileKind::Directory
        })
        || !root_matches(root_path, root)
    {
        return Err(());
    }
    Ok(manifest)
}

pub(in super::super) fn lookup_batch(
    cache: &Cache,
    root_path: &Path,
    root: &Root,
    identity: &serde_json::Value,
    route: &str,
) -> Result<Option<(String, BatchManifest)>, ()> {
    if !cache.admitted() || route_spec(route).is_none() {
        return Err(());
    }
    let Some(value) = cache
        .store
        .get(&cache.scope, &fingerprint(identity), 8192)
        .map_err(|_| ())?
    else {
        return Ok(None);
    };
    let binding: Binding = serde_json::from_value(value).map_err(|_| ())?;
    if binding.identity != *identity {
        return Err(());
    }
    let p = binding.batch;
    let manifest = verify_batch(
        root_path,
        root,
        &fingerprint(identity),
        route,
        &p.dir,
        &p.manifest_sha256,
        p.entry_count,
    )?;
    Ok(Some((p.dir, manifest)))
}

/// Verify a host-bound reference and every member of its batch.
pub(in super::super::super) fn verify_batch_reference(
    root_path: &Path,
    root: &Root,
    reference: &super::super::MediaArtifactReference,
) -> bool {
    let Some(dir_path) = reference.file_path.parent() else {
        return false;
    };
    if dir_path.parent() != Some(root_path) {
        return false;
    }
    let Some(dir) = dir_path.file_name().and_then(|n| n.to_str()) else {
        return false;
    };
    let route = if dir.starts_with("audio-segments-") {
        "audio-segments"
    } else if dir.starts_with("video-frames-") {
        "video-frames"
    } else {
        return false;
    };
    let Ok(stage) = root.open_dir(dir) else {
        return false;
    };
    let Ok(raw) = stage.read_file("batch.manifest", MAX_MANIFEST) else {
        return false;
    };
    let Ok(parsed) = serde_json::from_slice::<BatchManifest>(&raw) else {
        return false;
    };
    let Ok(manifest) = verify_batch(
        root_path,
        root,
        &reference.fingerprint,
        route,
        dir,
        &digest(&raw),
        parsed.entries.len(),
    ) else {
        return false;
    };
    manifest.entries.iter().any(|e| {
        root_path.join(dir).join(&e.name) == reference.file_path
            && e.mime == reference.mime_type
            && e.bytes == reference.byte_length
            && e.sha256 == reference.sha256
            && e.format == reference.format
            && e.role == reference.role
    })
}

struct Attempt<'a> {
    parent: &'a Root,
    dir: Root,
    name: String,
    identity: Identity,
    names: Vec<String>,
    retain: bool,
}
impl Drop for Attempt<'_> {
    fn drop(&mut self) {
        if self.retain {
            return;
        }
        for name in &self.names {
            let _ = self.dir.unlink_at(name);
        }
        let _ = self
            .parent
            .remove_private_empty_dir_at(&self.name, self.identity);
    }
}

/// One CAS is the only visibility point. Errors after an uncertain CAS retain the candidate.
pub(in super::super) fn publish_batch(
    cache: &Cache,
    root_path: &Path,
    root: &Root,
    identity: &serde_json::Value,
    route: &str,
    outputs: &[BatchOutput<'_>],
    cancel: &CancellationToken,
) -> Result<(String, BatchManifest, bool), ()> {
    publish_batch_inner(
        cache, root_path, root, identity, route, outputs, cancel, false, None,
    )
}

pub(in super::super) fn publish_audio_batch(
    cache: &Cache,
    root_path: &Path,
    root: &Root,
    identity: &serde_json::Value,
    outputs: &[BatchOutput<'_>],
    cancel: &CancellationToken,
) -> Result<(String, BatchManifest, bool), ()> {
    publish_batch_inner(
        cache,
        root_path,
        root,
        identity,
        "audio-segments",
        outputs,
        cancel,
        true,
        None,
    )
}

pub(in super::super) fn publish_video_batch(
    cache: &Cache,
    root_path: &Path,
    root: &Root,
    identity: &serde_json::Value,
    outputs: &[BatchOutput<'_>],
    cancel: &CancellationToken,
    sampled: usize,
) -> Result<(String, BatchManifest, bool), ()> {
    publish_batch_inner(
        cache,
        root_path,
        root,
        identity,
        "video-frames",
        outputs,
        cancel,
        false,
        Some(sampled),
    )
}

#[allow(clippy::too_many_arguments)]
fn publish_batch_inner(
    cache: &Cache,
    root_path: &Path,
    root: &Root,
    identity: &serde_json::Value,
    route: &str,
    outputs: &[BatchOutput<'_>],
    cancel: &CancellationToken,
    with_audio: bool,
    sampled: Option<usize>,
) -> Result<(String, BatchManifest, bool), ()> {
    let (role, format, mime) = route_spec(route).ok_or(())?;
    if outputs.len() > MAX_ENTRIES
        || cancel.is_cancelled()
        || !cache.admitted()
        || !root_matches(root_path, root)
        || root_path.canonicalize().ok().as_deref() != Some(root_path)
    {
        return Err(());
    }
    if let Some((dir, manifest)) = lookup_batch(cache, root_path, root, identity, route)? {
        return if cancel.is_cancelled() {
            Err(())
        } else {
            Ok((dir, manifest, true))
        };
    }
    let suffix = uuid::Uuid::new_v4();
    let staging = format!(".{route}-stage-{suffix}");
    let final_name = format!("{route}-{suffix}");
    root.mkdir_at(&staging, 0o700).map_err(|_| ())?;
    let dir = root.open_dir(&staging).map_err(|_| ())?;
    let info = dir.stat_at("").map_err(|_| ())?.info;
    let mut attempt = Attempt {
        parent: root,
        dir,
        name: staging,
        identity: info.identity,
        names: Vec::new(),
        retain: false,
    };
    if info.kind != FileKind::Directory
        || info.uid != noko_fsafe::current_euid()
        || info.mode & 0o777 != 0o700
        || attempt.dir.has_extended_acl().map_err(|_| ())?
    {
        return Err(());
    }
    let mut entries = Vec::with_capacity(outputs.len());
    for (i, output) in outputs.iter().enumerate() {
        let audio = with_audio && i == 0;
        let index = if with_audio && !audio { i - 1 } else { i };
        let name = if audio {
            "audio.mp3".to_owned()
        } else {
            format!("{role}-{index:04}.{format}")
        };
        let entry = BatchEntry {
            name: name.clone(),
            role: if audio { "audio" } else { role }.into(),
            format: format.into(),
            mime: mime.into(),
            bytes: output.bytes.len() as u64,
            sha256: digest(output.bytes),
            index: index as u32,
            start: output.start,
            end: output.end,
        };
        if cancel.is_cancelled()
            || entry.bytes == 0
            || entry.bytes > if audio { 96 * 1024 * 1024 } else { MAX_ENTRY }
            || !time_valid(&entry)
            || !magic(format, output.bytes)
        {
            return Err(());
        }
        attempt.names.push(name.clone());
        attempt
            .dir
            .write_atomic_without_acl(&name, output.bytes, 0o600)
            .map_err(|_| ())?;
        entries.push(entry);
    }
    let manifest = BatchManifest {
        route: route.into(),
        version: 1,
        fingerprint: fingerprint(identity),
        entries,
        sampled,
    };
    let raw = serde_json::to_vec(&manifest).map_err(|_| ())?;
    if raw.len() as u64 > MAX_MANIFEST {
        return Err(());
    }
    attempt.names.push("batch.manifest".into());
    attempt
        .dir
        .write_atomic_without_acl("batch.manifest", &raw, 0o600)
        .map_err(|_| ())?;
    attempt
        .dir
        .sync_dir(SyncMode::StandardFsync)
        .map_err(|_| ())?;
    if cancel.is_cancelled() {
        return Err(());
    }
    // A rename error is conservatively ambiguous; never delete a potentially moved directory.
    if root.rename_exclusive(&attempt.name, &final_name).is_err() {
        if root
            .stat_at(&final_name)
            .is_ok_and(|s| s.info.identity == attempt.identity)
        {
            attempt.name = final_name.clone();
        } else if !root
            .stat_at(&attempt.name)
            .is_ok_and(|s| s.info.identity == attempt.identity)
        {
            attempt.retain = true;
        }
        return Err(());
    }
    attempt.name = final_name.clone();
    root.sync_dir(SyncMode::StandardFsync).map_err(|_| ())?;
    verify_batch(
        root_path,
        root,
        &fingerprint(identity),
        route,
        &final_name,
        &digest(&raw),
        outputs.len(),
    )?;
    let value = serde_json::to_value(Binding {
        identity: identity.clone(),
        batch: Pointer {
            dir: final_name.clone(),
            manifest_sha256: digest(&raw),
            entry_count: outputs.len(),
        },
    })
    .map_err(|_| ())?;
    #[cfg(test)]
    TEST_EFFECT.with(|effect| {
        if effect.get() == 1 {
            cancel.cancel();
        }
    });
    if cancel.is_cancelled() || !cache.admitted() || !root_matches(root_path, root) {
        return Err(());
    }
    let result = cache
        .store
        .insert_if_absent(&cache.scope, &fingerprint(identity), &value, 8192);
    #[cfg(test)]
    if TEST_EFFECT.with(|effect| effect.get() == 2) && result.is_ok() {
        attempt.retain = true;
        return Err(());
    }
    match result {
        Ok(true) => {
            attempt.retain = true;
            Ok((final_name, manifest, false))
        }
        Ok(false) => {
            drop(attempt);
            let (dir, manifest) =
                lookup_batch(cache, root_path, root, identity, route)?.ok_or(())?;
            Ok((dir, manifest, true))
        }
        Err(_) => {
            attempt.retain = true;
            Err(())
        }
    }
}

#[cfg(test)]
#[path = "batch_tests.rs"]
mod tests;
