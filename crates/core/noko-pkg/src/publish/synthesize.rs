use super::PublishError;
use crate::{
    integrity::{Metadata, digest_tree},
    manifest::{
        INTEGRITY_FORMAT, MANIFEST_LIMIT, ManifestError, ManifestIntegrity, ManifestSource,
        NOKO_MANIFEST, PLUGIN_MANIFEST, PackageManifests, RIELA_MANIFEST, WorkflowManifest,
        valid_package_name,
    },
    registries::stat_optional,
};
use noko_dirtxn::pinfs::PinnedRoot;
use noko_fsafe::{FsafeError, Root};
use noko_registry::{IntegrityStatus, PackageManifestView, WorkflowEntry};

const DEFINITION: &str = "workflow.json";

pub(super) struct Synthesized {
    pub(super) bytes: Vec<u8>,
    pub(super) digest: String,
    pub(super) view: PackageManifestView,
}

/// Prepare a current manifest for a manifestless workflow without touching the source.
pub(super) fn prepare(source: &PinnedRoot) -> Result<Option<Synthesized>, PublishError> {
    source.require_configured_path_identity()?;
    let root = source.root();
    if has_manifest(root)? {
        return Ok(None);
    }

    let root_stat = root.stat_at("")?;
    let initial = root.stat_at(DEFINITION)?;
    if initial.info.size > MANIFEST_LIMIT {
        return Err(FsafeError::TooLarge.into());
    }
    #[cfg(unix)]
    let mut read = crate::checked_file::CheckedFile::open(root, DEFINITION, initial)?;
    #[cfg(unix)]
    let bytes = {
        use std::io::Read as _;
        let mut bytes = vec![0; initial.info.size as usize];
        read.file
            .read_exact(&mut bytes)
            .map_err(|source| FsafeError::Io {
                op: "read authored workflow definition",
                path: DEFINITION.into(),
                source,
            })?;
        read.verify(root, DEFINITION)?;
        bytes
    };
    #[cfg(not(unix))]
    let bytes = root.read_file(DEFINITION, MANIFEST_LIMIT)?;
    let workflow = noko_workflow::validate::validate_authored_bytes(&bytes).map_err(|_| {
        ManifestError::InvalidManifest("invalid authored workflow definition".into())
    })?;
    let name = workflow.id.as_str();
    if !valid_package_name(name) {
        return Err(ManifestError::InvalidManifest(
            "workflow ID is not a valid package name".into(),
        )
        .into());
    }

    let mut manifest: WorkflowManifest = serde_json::from_value(serde_json::json!({
        "name": name,
        "version": "0.1.0",
        "kind": "workflow",
        "workflowDirectory": ".",
        "tags": ["workflow"]
    }))?;
    let metadata = Metadata::Workflow(manifest.canonical_metadata()?);
    let digest = digest_tree(&root.stable_path()?, &metadata)?;

    source.require_configured_path_identity()?;
    if has_manifest(root)?
        || root.stat_at("")? != root_stat
        || !root.names_at("")?.iter().any(|name| name == DEFINITION)
    {
        return Err(FsafeError::IdentityChanged.into());
    }
    #[cfg(unix)]
    read.verify(root, DEFINITION)?;
    source.require_configured_path_identity()?;
    manifest.integrity = Some(ManifestIntegrity {
        algorithm: "sha256".into(),
        format: Some(INTEGRITY_FORMAT.into()),
        digest: digest.clone(),
        signatures: None,
    });
    let bytes = manifest.encode_noko()?;
    let package = PackageManifests {
        workflow: Some((ManifestSource::Noko, manifest)),
        plugin: None,
    };
    let view = package.make_view(
        vec![WorkflowEntry {
            id: name.into(),
            path: Default::default(),
        }],
        IntegrityStatus::Verified,
    )?;
    Ok(Some(Synthesized {
        bytes,
        digest,
        view,
    }))
}

fn has_manifest(root: &Root) -> Result<bool, FsafeError> {
    for name in [NOKO_MANIFEST, RIELA_MANIFEST, PLUGIN_MANIFEST] {
        if stat_optional(root, name)?.is_some() {
            return Ok(true);
        }
    }
    Ok(false)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::integrity::inspect_package;
    use std::{fs, os::unix::fs::symlink, path::Path};

    fn fixture(path: &Path, definition: &str) -> PinnedRoot {
        fs::create_dir(path).unwrap();
        fs::write(path.join(DEFINITION), definition).unwrap();
        fs::write(path.join("payload.txt"), "example").unwrap();
        PinnedRoot::open_from_slash(path, false, None).unwrap()
    }

    #[test]
    fn synthesized_manifest_matches_inspection_of_detached_copy() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let original = base.join("source");
        let definition = r#"{"workflowId":"fixture","nodes":[]}"#;
        let source = fixture(&original, definition);

        let prepared = prepare(&source).unwrap().unwrap();
        let manifest = WorkflowManifest::decode(&prepared.bytes, ManifestSource::Noko).unwrap();
        assert_eq!(manifest.name, "fixture");
        assert_eq!(manifest.version.as_deref(), Some("0.1.0"));
        assert_eq!(manifest.workflow_directory.as_deref(), Some("."));
        let integrity = manifest.integrity.unwrap();
        assert_eq!(integrity.algorithm, "sha256");
        assert_eq!(integrity.format.as_deref(), Some(INTEGRITY_FORMAT));
        assert_eq!(integrity.digest, prepared.digest);
        assert_eq!(
            fs::read_to_string(original.join(DEFINITION)).unwrap(),
            definition
        );
        assert_eq!(source.root().names_at("").unwrap().len(), 2);

        let detached = base.join("detached");
        let detached_root = fixture(&detached, definition);
        let before_write = prepare(&detached_root).unwrap().unwrap();
        assert_eq!(before_write.bytes, prepared.bytes);
        fs::write(detached.join(NOKO_MANIFEST), &prepared.bytes).unwrap();
        let checked = inspect_package(&detached).unwrap();
        assert_eq!(checked.digest(), prepared.digest);
        assert_eq!(checked.declared_checksum_matches(), Some(true));
        assert_eq!(
            checked.registry_view(Some(&prepared.digest)).unwrap(),
            prepared.view
        );
        assert!(prepare(&detached_root).unwrap().is_none());

        fs::write(detached.join("payload.txt"), "changed").unwrap();
        assert_eq!(
            inspect_package(&detached)
                .unwrap()
                .declared_checksum_matches(),
            Some(false)
        );
    }

    #[test]
    fn synthesis_only_applies_when_all_manifest_paths_are_absent() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        for name in [NOKO_MANIFEST, RIELA_MANIFEST, PLUGIN_MANIFEST] {
            let path = base.join(format!("case-{name}"));
            let source = fixture(&path, r#"{"id":"fixture"}"#);
            fs::write(path.join(name), b"malformed existing manifest").unwrap();
            assert!(prepare(&source).unwrap().is_none());
            assert!(inspect_package(&path).is_err());
            assert_eq!(
                fs::read(path.join(name)).unwrap(),
                b"malformed existing manifest"
            );
        }
        let path = base.join("plugin-only");
        fs::create_dir(&path).unwrap();
        fs::write(
            path.join(PLUGIN_MANIFEST),
            "id = \"fixture\"\nname = \"Fixture\"\nversion = \"1.0.0\"\n",
        )
        .unwrap();
        let plugin = PinnedRoot::open_from_slash(&path, false, None).unwrap();
        assert!(prepare(&plugin).unwrap().is_none());

        let path = base.join("dangling");
        let source = fixture(&path, r#"{"id":"fixture"}"#);
        symlink("missing", path.join(NOKO_MANIFEST)).unwrap();
        assert!(prepare(&source).unwrap().is_none());
        assert_eq!(
            fs::read_link(path.join(NOKO_MANIFEST)).unwrap(),
            Path::new("missing")
        );
    }

    #[test]
    fn synthesis_rejects_invalid_authored_workflow_and_rebound_source() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        for (index, definition) in [
            r#"{"id":"fixture","id":"other"}"#,
            r#"{"id":"fixture","requiredEnvironment":["INVALID=NAME"]}"#,
            r#"{"id":"noko/fixture"}"#,
        ]
        .into_iter()
        .enumerate()
        {
            let original = base.join(index.to_string());
            let source = fixture(&original, definition);
            assert!(matches!(prepare(&source), Err(PublishError::Manifest(_))));
            assert_eq!(source.root().names_at("").unwrap().len(), 2);
        }
        let original = base.join("source");
        let source = fixture(&original, r#"{"id":"fixture"}"#);
        fs::rename(original.join(DEFINITION), base.join("uppercase.json")).unwrap();
        fs::rename(base.join("uppercase.json"), original.join("WORKFLOW.JSON")).unwrap();
        assert!(prepare(&source).is_err());
        fs::rename(original.join("WORKFLOW.JSON"), original.join(DEFINITION)).unwrap();
        fs::rename(&original, base.join("retired")).unwrap();
        let replacement = fixture(&original, r#"{"id":"replacement"}"#);
        assert!(matches!(prepare(&source), Err(PublishError::Filesystem(_))));
        assert_eq!(replacement.root().names_at("").unwrap().len(), 2);
    }
}
