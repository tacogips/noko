//! Lock-scoped admission and replay for installed package sources.
use super::super::{ActivationStore, CatalogEntry, ResolveError};
use super::{
    AdmittedSourceWitness, Catalog, CatalogError, CatalogScope, CatalogSource, OriginId, Root,
};
use noko_dirtxn::pinfs::Detached;
use noko_fsafe::{FileKind, FsafeError, Identity, StatInfo};
use noko_workflow::model::AuthoredWorkflow;
use ring::digest::{Context, SHA256};
use serde::{Deserialize, Serialize};
use std::{
    io::Read,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct PackageSourceWitness {
    pub(super) installation: PathBuf,
    installation_dev: u64,
    installation_ino: u64,
    workflow_relative: String,
}

impl Catalog {
    pub(super) fn admit_package_consolidation_source(
        &self,
        entry: &CatalogEntry,
        include_deactivated: bool,
    ) -> Result<AdmittedSourceWitness, CatalogError> {
        self.with_verified_package_workflow(entry, |installation, workflow| {
            let installation_path = installation.stable_path()?;
            let workflow_relative = entry
                .locator
                .strip_prefix(&installation_path)
                .ok()
                .and_then(Path::to_str)
                .ok_or(CatalogError::InvalidSource)?
                .to_owned();
            let installation_id = installation.identity();
            let witness = AdmittedSourceWitness {
                locator: entry.locator.clone(),
                scope: entry.scope,
                source: CatalogSource::Package,
                name: entry.candidate.workflow_name.clone(),
                workflow_id: entry.workflow_id.clone(),
                origin: entry.candidate.origin_id.clone(),
                dev: entry.identity.dev,
                ino: entry.identity.ino,
                digest: installation_digest(installation, &workflow_relative, &entry.workflow_id)?,
                registry_dev: None,
                registry_ino: None,
                package: Some(PackageSourceWitness {
                    installation: installation_path,
                    installation_dev: installation_id.dev,
                    installation_ino: installation_id.ino,
                    workflow_relative,
                }),
            };
            let origin = witness.package_origin()?;
            let package = witness
                .package
                .as_ref()
                .ok_or(CatalogError::InvalidSource)?;
            package.verify_roots(&witness, installation, workflow)?;

            let activation = ActivationStore::new(self.home.join("workflow-state"));
            if !include_deactivated && !activation.is_active(&origin)? {
                return Err(CatalogError::Resolve(ResolveError::WorkflowDeactivated));
            }

            Ok(witness)
        })?
    }
}

impl AdmittedSourceWitness {
    /// Validate authenticated package evidence without relying on the admission adapter.
    pub(super) fn validate_package(&self) -> Result<OriginId, CatalogError> {
        let origin = self.package_origin()?;
        let package = self.package.as_ref().ok_or(CatalogError::InvalidSource)?;
        let installation = Root::open(&package.installation, true, None)?;
        let workflow = installation.open_dir(&package.workflow_relative)?;
        package.verify_roots(self, &installation, &workflow)?;
        if installation_digest(&installation, &package.workflow_relative, &self.workflow_id)?
            != self.digest
        {
            return Err(CatalogError::InvalidSource);
        }
        package.verify_roots(self, &installation, &workflow)?;
        Ok(origin)
    }

    fn package_origin(&self) -> Result<OriginId, CatalogError> {
        if self.source != CatalogSource::Package
            || self.registry_dev.is_some()
            || self.registry_ino.is_some()
        {
            return Err(CatalogError::InvalidSource);
        }
        let scope = match self.scope {
            CatalogScope::Project => "project",
            CatalogScope::User => "user",
        };
        let origin = OriginId::derive(
            scope,
            "package",
            "immutable",
            &self.name,
            &self.workflow_id,
            self.locator.to_str().ok_or(CatalogError::InvalidSource)?,
        );
        if origin.0 != self.origin {
            return Err(CatalogError::InvalidSource);
        }
        Ok(origin)
    }
}

impl PackageSourceWitness {
    fn verify_roots(
        &self,
        witness: &AdmittedSourceWitness,
        installation: &Root,
        workflow: &Root,
    ) -> Result<(), CatalogError> {
        let installation_identity = Identity {
            dev: self.installation_dev,
            ino: self.installation_ino,
        };
        let workflow_identity = witness.identity();
        if !self.installation.is_absolute()
            || installation.identity() != installation_identity
            || installation.stable_path()? != self.installation
            || Root::open(&self.installation, true, None)?.identity() != installation_identity
            || self.installation.join(&self.workflow_relative) != witness.locator
            || workflow.identity() != workflow_identity
            || workflow.stable_path()? != witness.locator
            || installation.open_dir(&self.workflow_relative)?.identity() != workflow_identity
        {
            return Err(CatalogError::InvalidSource);
        }
        Ok(())
    }
}

fn installation_digest(
    installation: &Root,
    workflow_relative: &str,
    workflow_id: &str,
) -> Result<String, CatalogError> {
    let root_info = installation.stat_at("")?;
    let entries = inventory(installation)?;
    let detached = Detached::create(&std::env::temp_dir())?;
    let result = (|| {
        installation.copy_tree("", detached.root(), "capture")?;
        let capture = detached.root().open_dir("capture")?;
        let captured_path = capture.stable_path()?;
        let captured_entries = inventory(&capture)?;
        if entries.len() != captured_entries.len() {
            return Err(CatalogError::InvalidSource);
        }
        let workflow: AuthoredWorkflow = serde_json::from_slice(
            &capture
                .open_dir(workflow_relative)?
                .read_file("workflow.json", 16 * 1024 * 1024)?,
        )?;
        if workflow.id.as_str() != workflow_id {
            return Err(CatalogError::InvalidSource);
        }
        let mut digest = Context::new(&SHA256);
        digest.update(b"noko-consolidation-source-v2\0");
        digest.update(&(root_info.info.mode & 0o7777).to_be_bytes());
        let mut buffer = [0_u8; 64 * 1024];
        for ((path, source), (name, copied)) in entries.iter().zip(&captured_entries) {
            if path != name
                || source.info.kind != copied.info.kind
                || source.info.mode & 0o777 != copied.info.mode & 0o777
            {
                return Err(CatalogError::InvalidSource);
            }
            digest.update(&(path.len() as u64).to_be_bytes());
            digest.update(path.as_bytes());
            digest.update(&source.info.mode.to_be_bytes());
            match source.info.kind {
                FileKind::Directory => digest.update(&[0]),
                FileKind::Regular => {
                    digest.update(&[1]);
                    digest.update(&source.info.size.to_be_bytes());
                    if source.info.size != copied.info.size {
                        return Err(CatalogError::InvalidSource);
                    }
                    hash_captured_file(
                        &capture,
                        &captured_path,
                        path,
                        copied,
                        &mut buffer,
                        &mut digest,
                    )?;
                }
                _ => return Err(CatalogError::InvalidSource),
            }
        }
        if inventory(installation)? != entries || installation.stat_at("")? != root_info {
            return Err(CatalogError::InvalidSource);
        }
        Ok(digest
            .finish()
            .as_ref()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect())
    })();
    let cleanup = match detached.root().stat_at("capture") {
        Ok(_) => detached.root().remove_sealed_tree("capture"),
        Err(FsafeError::Io { ref source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
            Ok(())
        }
        Err(error) => Err(error),
    };
    let close = detached.close();
    let digest = result?;
    cleanup?;
    close?;
    Ok(digest)
}

fn inventory(root: &Root) -> Result<Vec<(String, StatInfo)>, CatalogError> {
    root.inventory()?
        .into_iter()
        .map(|entry| {
            let stat = root.stat_at(&entry.path)?;
            if stat.info != entry.info {
                return Err(CatalogError::InvalidSource);
            }
            Ok((entry.path, stat))
        })
        .collect()
}

fn hash_captured_file(
    capture: &Root,
    captured_path: &Path,
    path: &str,
    expected: &StatInfo,
    buffer: &mut [u8],
    digest: &mut Context,
) -> Result<(), CatalogError> {
    let io = |source| FsafeError::Io {
        op: "read captured package file",
        path: path.to_owned(),
        source,
    };
    // Only the owner-private copy is opened by pathname. Authenticate its
    // pinned inventory and the opened regular file before streaming any bytes.
    if capture.stat_at(path)? != *expected {
        return Err(CatalogError::InvalidSource);
    }
    let mut file = std::fs::File::open(captured_path.join(path)).map_err(&io)?;
    let opened = file.metadata().map_err(&io)?;
    if !opened.is_file()
        || opened.dev() != expected.info.identity.dev
        || opened.ino() != expected.info.identity.ino
        || opened.len() != expected.info.size
    {
        return Err(CatalogError::InvalidSource);
    }
    let mut remaining = expected.info.size;
    loop {
        let count = file.read(buffer).map_err(&io)?;
        if count == 0 {
            break;
        }
        remaining = remaining
            .checked_sub(count as u64)
            .ok_or(CatalogError::InvalidSource)?;
        digest.update(&buffer[..count]);
    }
    if remaining != 0 || capture.stat_at(path)? != *expected {
        return Err(CatalogError::InvalidSource);
    }
    Ok(())
}

#[cfg(all(test, unix))]
mod tests {
    use super::super::tree_digest;
    use super::*;
    use crate::{
        IntegrityStatus, PackageKind, PackageManifestView, WorkflowEntry,
        catalog::{CatalogPackage, PackageReader, WorkflowQuery, WorkflowScope},
        compact::closure_revision,
        mutable::MutableRegistry,
    };
    use std::{
        fs,
        os::unix::fs::PermissionsExt,
        sync::{Arc, Mutex},
    };

    struct VerifiedFixture {
        locked: Mutex<()>,
        revision: String,
    }

    impl PackageReader for VerifiedFixture {
        fn read_verified(
            &self,
            _package: &CatalogPackage,
            _workflow_id: &str,
        ) -> Result<Vec<u8>, CatalogError> {
            panic!("package witness admission requires the installation, not definition bytes");
        }

        fn with_verified_installation(
            &self,
            package: &CatalogPackage,
            workflow_id: &str,
            visit: &mut dyn FnMut(&Root) -> Result<(), CatalogError>,
        ) -> Result<(), CatalogError> {
            assert_eq!(workflow_id, "example");
            let _held = self.locked.lock().unwrap();
            let verify = || {
                if closure_revision(&package.root).map_err(|_| CatalogError::InvalidSource)?
                    != self.revision
                {
                    return Err(CatalogError::Resolve(ResolveError::DigestMismatch));
                }
                Ok(())
            };
            verify()?;
            visit(&Root::open(&package.root, true, None)?)?;
            verify()
        }
    }

    #[test]
    fn package_witness_authenticates_complete_installation_without_reader_on_replay() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let project = base.join("project");
        let home = base.join("home");
        let installation = base.join("installed");
        let workflow = installation.join("workflows/main");
        fs::create_dir(&project).unwrap();
        fs::create_dir_all(&workflow).unwrap();
        fs::write(
            workflow.join("workflow.json"),
            br#"{"id":"example","nodes":[]}"#,
        )
        .unwrap();
        let library = installation.join("library");
        let library_bytes = vec![b'a'; 128 * 1024 + 17];
        fs::write(&library, &library_bytes).unwrap();
        fs::set_permissions(&library, fs::Permissions::from_mode(0o644)).unwrap();
        let registry = MutableRegistry::new(home.join("temporary-workflows"), base.clone());
        let catalog =
            Catalog::new(project, home, registry.clone()).with_packages(vec![CatalogPackage {
                scope: CatalogScope::Project,
                root: installation.clone(),
                manifest: PackageManifestView {
                    name: "package-name".into(),
                    version: "1".into(),
                    kind: PackageKind::Workflow,
                    workflows: vec![WorkflowEntry {
                        id: "example".into(),
                        path: PathBuf::from("workflows/main"),
                    }],
                    integrity: IntegrityStatus::Verified,
                    plugin_actions: vec![],
                },
            }]);
        let query = WorkflowQuery {
            scope: WorkflowScope::Auto,
            name: "package-name".into(),
            origin_id: None,
            include_deactivated: false,
        };
        assert!(matches!(
            catalog.admit_consolidation_source(&query),
            Err(CatalogError::UnsupportedPackageClosure)
        ));
        let catalog = catalog.with_package_reader(Arc::new(VerifiedFixture {
            locked: Mutex::new(()),
            revision: closure_revision(&installation).unwrap(),
        }));
        let witness = catalog.admit_consolidation_source(&query).unwrap();
        let origin = catalog.resolve(&query).unwrap().candidate.origin_id;
        assert_eq!(witness.origin(), origin);
        assert_eq!(witness.locator(), installation);

        let encoded = serde_json::to_vec(&witness).unwrap();
        drop(catalog);
        let decoded: AdmittedSourceWitness = serde_json::from_slice(&encoded).unwrap();
        assert_eq!(decoded.validate(&registry).unwrap(), OriginId(origin));

        let mut wrong = decoded.clone();
        wrong.package = None;
        assert!(wrong.validate(&registry).is_err());
        wrong = decoded.clone();
        wrong.package.as_mut().unwrap().workflow_relative = "workflows".into();
        assert!(wrong.validate(&registry).is_err());
        wrong = decoded.clone();
        wrong.origin.push('x');
        assert!(wrong.validate(&registry).is_err());

        let mut changed = library_bytes.clone();
        *changed.last_mut().unwrap() = b'b';
        fs::write(&library, changed).unwrap();
        assert!(decoded.validate(&registry).is_err());
        fs::write(&library, library_bytes).unwrap();
        fs::set_permissions(&library, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(decoded.validate(&registry).is_err());
        fs::set_permissions(&library, fs::Permissions::from_mode(0o644)).unwrap();
        decoded.validate(&registry).unwrap();

        let holder = Root::open(&base, true, None).unwrap();
        Root::open(&installation, true, None)
            .unwrap()
            .copy_tree("", &holder, "replacement")
            .unwrap();
        fs::rename(&installation, base.join("original")).unwrap();
        fs::rename(base.join("replacement"), &installation).unwrap();
        assert_eq!(
            tree_digest(&Root::open(&installation, true, None).unwrap()).unwrap(),
            decoded.digest
        );
        assert!(decoded.validate(&registry).is_err());

        fs::rename(&installation, base.join("replacement")).unwrap();
        fs::rename(base.join("original"), &installation).unwrap();
        decoded.validate(&registry).unwrap();
        fs::rename(&workflow, base.join("original-workflow")).unwrap();
        fs::rename(base.join("replacement/workflows/main"), &workflow).unwrap();
        assert_eq!(
            tree_digest(&Root::open(&installation, true, None).unwrap()).unwrap(),
            decoded.digest
        );
        assert!(decoded.validate(&registry).is_err());
    }
}
