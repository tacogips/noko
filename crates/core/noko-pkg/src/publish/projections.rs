//! Deterministic publication metadata previews.

pub(super) mod rollback;

use std::collections::BTreeMap;

use noko_registry::{PackageKind, PackageManifestView};
use serde_json::{Value, json};

use super::{PublishError, PublishMode, PublishRequest};
use crate::{index::PublicationRecord, loop_readiness::Issue};

fn json_bytes(value: &Value) -> Result<Vec<u8>, PublishError> {
    let mut value = value.clone();
    value.sort_all_objects();
    let mut bytes = serde_json::to_vec_pretty(&value)?;
    bytes.push(b'\n');
    Ok(bytes)
}

pub(super) fn render(
    request: &PublishRequest,
    view: &PackageManifestView,
    record: &PublicationRecord,
    issues: &[Issue],
    valid: bool,
    backends: &[String],
) -> Result<BTreeMap<String, Vec<u8>>, PublishError> {
    let key = crate::index::package_filesystem_key(&record.package_name);
    let source = request
        .source
        .to_str()
        .ok_or(noko_fsafe::FsafeError::InvalidPath)?;
    let workflow = view.workflows.first().map(|workflow| workflow.id.as_str());
    let kind = match view.kind {
        PackageKind::Workflow => "workflow",
        PackageKind::Plugin => "plugin",
        PackageKind::Combined => "combined",
    };
    let tags = if view.workflows.is_empty() {
        vec![]
    } else {
        vec!["workflow"]
    };
    let mode = match request.mode {
        PublishMode::Direct => "direct",
        PublishMode::PullRequest => "pull-request",
    };
    let mut files = BTreeMap::new();
    let mut cache = json!({
        "name": record.package_name, "version": view.version, "kind": kind,
        "tags": tags, "packageDirectory": source, "workflowDirectory": ".",
        "valid": valid, "issues": issues,
    });
    if !backends.is_empty() {
        cache["backends"] = json!(backends);
    }
    files.insert(format!("package-cache/{key}.json"), json_bytes(&cache)?);
    files.insert(
        format!("package-locks/{key}.json"),
        json_bytes(&json!({
            "name": record.package_name, "version": view.version,
            "registry": record.registry_id, "registryUrl": request.registry_url,
            "registryRef": request.branch, "checksum": record.checksum,
            "checksumAlgorithm": "noko-pkg-sha256-v1",
        }))?,
    );
    files.insert(
        format!("package-native-addons/{key}.json"),
        json_bytes(&json!({
            "packageName": record.package_name, "nativeAddonCount": 0,
            "nativeAddonNames": [], "dependencyNativeLockCount": 0,
            "evidence": "validated-manifest-native-addon-publish-record",
        }))?,
    );
    files.insert(format!("skills/{key}/SKILL.md"), format!(
        "# {}\n\nSwift-projected workflow package skill for deterministic local package execution.",
        record.package_name
    ).into_bytes());
    files.insert(
        format!("package-registry/{key}.json"),
        json_bytes(&json!({
            "packageName": record.package_name, "packageId": record.package_name,
            "workflowName": workflow, "workflowDirectory": source,
            "registry": record.registry_id, "registryUrl": request.registry_url,
            "registryRef": request.branch, "checksum": record.checksum,
            "checksumAlgorithm": "noko-pkg-sha256-v1", "backends": backends,
            "mode": mode, "commitSha": null, "prUrl": null, "dryRun": request.dry_run,
        }))?,
    );
    Ok(files)
}

type FileContents = (Vec<u8>, u32);

/// An admitted projection preimage, captured before publication begins.
pub(super) type Preimage = (String, Option<noko_fsafe::StatInfo>, Option<FileContents>);
/// The identity and bytes confirmed by the projection writer.
pub(super) struct Postimage {
    pub path: String,
    pub identity: noko_fsafe::Identity,
    pub data: FileContents,
    pub parent: noko_fsafe::Identity,
}

#[derive(Default)]
pub(super) struct PublishedProjections {
    pub files: Vec<Postimage>,
    pub created_dirs: Vec<super::local::CreatedDirectory>,
}

struct WrittenProjection {
    postimage: Postimage,
    previous: Option<FileContents>,
}

/// Whether any publication-owned projection is still uncertain after rollback.
#[derive(Debug)]
pub(super) enum WriteFailure {
    Restored(PublishError),
    Uncertain {
        source: Box<PublishError>,
        rollback: Option<Box<PublishError>>,
    },
}

/// Publish projections while retaining writer-confirmed rollback snapshots.
pub(super) fn write(
    root: &noko_fsafe::Root,
    files: &BTreeMap<String, Vec<u8>>,
    preimages: &[Preimage],
    force: bool,
) -> Result<PublishedProjections, WriteFailure> {
    use super::local::replace::{self, RecordWriteFailure};
    use crate::registries::stat_optional;
    use crate::store_lock::StoreGuard;
    use noko_fsafe::{FileKind, FsafeError};

    let pinned = root
        .open_dir("")
        .map_err(|error| WriteFailure::Restored(error.into()))?;
    let guard =
        StoreGuard::exclusive(pinned).map_err(|error| WriteFailure::Restored(error.into()))?;
    let root = guard.root();
    let mut created_dirs = Vec::new();
    let mut written = Vec::new();
    let mut file_uncertain = false;
    let operation = (|| {
        for path in files.keys() {
            let mut prefix = String::new();
            let mut components = path.split('/').peekable();
            while let Some(component) = components.next() {
                if components.peek().is_none() {
                    break;
                }
                if !prefix.is_empty() {
                    prefix.push('/');
                }
                prefix.push_str(component);
                if stat_optional(root, &prefix)?.is_none() {
                    created_dirs.push(super::local::CreatedDirectory::create(
                        root, &prefix, 0o700,
                    )?);
                }
                let _ = root.open_dir(&prefix)?;
            }
        }
        for (path, bytes) in files {
            let (_, before, previous) = preimages
                .iter()
                .find(|(name, _, _)| name == path)
                .ok_or(FsafeError::IdentityChanged)?;
            if before.is_some() && !force {
                return Err(FsafeError::AlreadyExists.into());
            }
            if before.is_some_and(|info| info.info.kind != FileKind::Regular) {
                return Err(FsafeError::NotRegular.into());
            }
            let (parent_path, leaf) = path.rsplit_once('/').ok_or(FsafeError::InvalidPath)?;
            let parent = root.open_dir(parent_path)?;
            let validate_parent = || -> Result<(), PublishError> {
                guard.require_current_lock()?;
                if root.open_dir(parent_path)?.identity() != parent.identity() {
                    return Err(FsafeError::IdentityChanged.into());
                }
                Ok(())
            };
            let (identity, mode) = match replace::publish_file_observed(
                &parent,
                leaf,
                *before,
                previous.as_ref(),
                bytes,
                0o644,
                validate_parent,
            ) {
                Ok(written) => written,
                Err(RecordWriteFailure::NotPublished(error)) => return Err(error),
                Err(RecordWriteFailure::Uncertain(error)) => {
                    file_uncertain = true;
                    return Err(error);
                }
            };
            written.push(WrittenProjection {
                postimage: Postimage {
                    path: path.clone(),
                    identity,
                    data: (bytes.clone(), mode),
                    parent: parent.identity(),
                },
                previous: previous.clone(),
            });
            validate_parent()?;
        }
        guard.require_current_lock()?;
        Ok::<(), PublishError>(())
    })();
    if let Err(source) = operation {
        let restore = || -> Result<(), PublishError> {
            for projection in written.iter().rev() {
                let postimage = &projection.postimage;
                let (parent_path, leaf) = postimage
                    .path
                    .rsplit_once('/')
                    .ok_or(FsafeError::InvalidPath)?;
                guard.require_current_lock()?;
                let parent = root.open_dir(parent_path)?;
                if parent.identity() != postimage.parent {
                    return Err(FsafeError::IdentityChanged.into());
                }
                rollback::restore(
                    &parent,
                    leaf,
                    postimage.identity,
                    &postimage.data,
                    projection.previous.as_ref(),
                )?;
                if root.open_dir(parent_path)?.identity() != parent.identity() {
                    return Err(FsafeError::IdentityChanged.into());
                }
            }
            for directory in created_dirs.iter().rev() {
                guard.require_current_lock()?;
                directory.remove_if_empty(root)?;
            }
            Ok(())
        };
        let rollback = restore().err();
        return Err(if file_uncertain || rollback.is_some() {
            WriteFailure::Uncertain {
                source: Box::new(source),
                rollback: rollback.map(Box::new),
            }
        } else {
            WriteFailure::Restored(source)
        });
    }
    Ok(PublishedProjections {
        files: written
            .into_iter()
            .map(|projection| projection.postimage)
            .collect(),
        created_dirs,
    })
}

/// Apply verified Git transport results to the registry metadata projection.
pub(super) fn set_transport_outcome(
    files: &mut BTreeMap<String, Vec<u8>>,
    record: &PublicationRecord,
    commit_sha: Option<&str>,
    pr_url: Option<&str>,
) -> Result<(), PublishError> {
    let key = crate::index::package_filesystem_key(&record.package_name);
    let path = format!("package-registry/{key}.json");
    let bytes = files
        .get_mut(&path)
        .ok_or(noko_fsafe::FsafeError::InvalidPath)?;
    let mut value: Value = serde_json::from_slice(bytes)?;
    value["commitSha"] = json!(commit_sha);
    value["prUrl"] = json!(pr_url);
    *bytes = json_bytes(&value)?;
    Ok(())
}

#[cfg(all(test, unix))]
mod tests;

#[cfg(test)]
mod canonical_projection_tests {
    #[test]
    fn sorts_nested_objects_and_retains_newline() {
        let value = serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":0}"#).unwrap();
        assert_eq!(
            super::json_bytes(&value).unwrap(),
            b"{\n  \"a\": 0,\n  \"z\": {\n    \"a\": 2,\n    \"z\": 1\n  }\n}\n"
        );
    }
}
