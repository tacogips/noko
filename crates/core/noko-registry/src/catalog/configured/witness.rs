//! Durable evidence for a source selected by the configured catalog.
mod package;
use super::{Catalog, CatalogError, CatalogScope, CatalogSource, OriginId, Root, WorkflowQuery};
use crate::mutable::{MutableRegistry, store::CatalogSession};
use noko_fsafe::{FileKind, Identity};
use package::PackageSourceWitness;
use serde::{Deserialize, Serialize};
use std::fmt::Write;
use std::path::{Path, PathBuf};

/// A journal-owned witness. Deserialize only from an authenticated private journal.
/// Validation is read-only and does not admit untrusted caller-provided locators.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct AdmittedSourceWitness {
    locator: PathBuf,
    scope: CatalogScope,
    source: CatalogSource,
    name: String,
    workflow_id: String,
    origin: String,
    dev: u64,
    ino: u64,
    // Package witnesses hash the complete installation. Other witnesses hash the source.
    digest: String,
    registry_dev: Option<u64>,
    registry_ino: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    package: Option<PackageSourceWitness>,
}

impl Catalog {
    /// Select and pin a configured source for a later authenticated journal replay.
    /// Installed packages require whole-tree verification under the package lock.
    #[cfg(test)]
    pub(crate) fn admit_consolidation_source(
        &self,
        query: &WorkflowQuery,
    ) -> Result<AdmittedSourceWitness, CatalogError> {
        let session = self.optional_session()?;
        self.admit_consolidation_source_locked(session.as_ref(), query)
    }

    pub(crate) fn admit_consolidation_source_locked(
        &self,
        session: Option<&CatalogSession<'_>>,
        query: &WorkflowQuery,
    ) -> Result<AdmittedSourceWitness, CatalogError> {
        let selected = self.resolve_locked(session, query)?;
        if selected.source == CatalogSource::Package {
            return self.admit_package_consolidation_source(&selected, query.include_deactivated);
        }
        let (entry, _) = self.fetch_locked(session, query)?;
        if entry.candidate != selected.candidate
            || entry.workflow_id != selected.workflow_id
            || entry.source != selected.source
            || entry.locator != selected.locator
            || entry.identity != selected.identity
        {
            return Err(CatalogError::InvalidSource);
        }
        let root = if entry.mutable {
            let held = session.ok_or(CatalogError::InvalidSource)?;
            held.registry.open_dir(&entry.workflow_id)?
        } else {
            Root::open(&entry.locator, true, None)?
        };
        if root.identity() != entry.identity || root.stable_path()? != entry.locator {
            return Err(CatalogError::InvalidSource);
        }
        let digest = tree_digest(&root)?;
        let identity = root.identity();
        let registry_identity = if entry.mutable {
            Some(
                session
                    .ok_or(CatalogError::InvalidSource)?
                    .registry
                    .identity(),
            )
        } else {
            None
        };
        let witness = AdmittedSourceWitness {
            locator: entry.locator,
            scope: entry.scope,
            source: entry.source,
            name: entry.candidate.workflow_name,
            workflow_id: entry.workflow_id,
            origin: entry.candidate.origin_id,
            dev: identity.dev,
            ino: identity.ino,
            digest,
            registry_dev: registry_identity.map(|id| id.dev),
            registry_ino: registry_identity.map(|id| id.ino),
            package: None,
        };
        witness.validate(&self.registry)?;
        Ok(witness)
    }
}
impl AdmittedSourceWitness {
    pub(crate) fn origin(&self) -> &str {
        &self.origin
    }

    /// The protected source root for history-destination overlap checks.
    pub(crate) fn locator(&self) -> &Path {
        self.package
            .as_ref()
            .map_or(self.locator.as_path(), |package| {
                package.installation.as_path()
            })
    }

    pub(crate) fn mutable_id(&self) -> Option<&str> {
        (self.source == CatalogSource::Mutable).then_some(&self.workflow_id)
    }

    pub(crate) fn identity(&self) -> Identity {
        Identity {
            dev: self.dev,
            ino: self.ino,
        }
    }

    /// Authenticate the original registry and locator independently of the current tree name.
    pub(crate) fn validate_mutable_origin(
        &self,
        registry: &MutableRegistry,
    ) -> Result<OriginId, CatalogError> {
        if self.source != CatalogSource::Mutable
            || self.package.is_some()
            || self.scope != CatalogScope::User
            || self.name != self.workflow_id
        {
            return Err(CatalogError::InvalidSource);
        }
        crate::mutable::validate_workflow_id(&self.workflow_id)
            .map_err(|_| CatalogError::InvalidSource)?;
        let registry_root = Root::open(&registry.directory, true, None)?;
        let id = registry_root.identity();
        let origin = registry.origin(&self.workflow_id);
        if self.registry_dev != Some(id.dev)
            || self.registry_ino != Some(id.ino)
            || registry_root.stable_path()?.join(&self.workflow_id) != self.locator
            || origin != self.origin
        {
            return Err(CatalogError::InvalidSource);
        }
        Ok(OriginId(origin))
    }

    /// Verify the exact original tree at a descriptor-relative live or backup name.
    pub(crate) fn validate_relocated(&self, parent: &Root, name: &str) -> Result<(), CatalogError> {
        let path = parent.stable_path()?.join(name);
        let root = parent.open_dir(name)?;
        self.validate_tree(&root, &path)?;
        if parent.open_dir(name)?.identity() != self.identity() {
            return Err(CatalogError::InvalidSource);
        }
        Ok(())
    }

    /// Revalidate a witness from an authenticated private journal before applying it.
    pub(crate) fn validate(&self, registry: &MutableRegistry) -> Result<OriginId, CatalogError> {
        if self.source == CatalogSource::Package {
            return self.validate_package();
        }
        if self.package.is_some() {
            return Err(CatalogError::InvalidSource);
        }
        let expected = if self.source == CatalogSource::Mutable {
            self.validate_mutable_origin(registry)?
        } else {
            if !matches!(self.source, CatalogSource::Authored | CatalogSource::Direct)
                || self.registry_dev.is_some()
                || self.registry_ino.is_some()
            {
                return Err(CatalogError::InvalidSource);
            }
            let scope = match self.scope {
                CatalogScope::Project => "project",
                CatalogScope::User => "user",
            };
            OriginId::derive(
                scope,
                "workflow",
                "immutable",
                &self.name,
                &self.workflow_id,
                self.locator.to_str().ok_or(CatalogError::InvalidSource)?,
            )
        };
        if expected.0 != self.origin {
            return Err(CatalogError::InvalidSource);
        }
        let root = Root::open(&self.locator, true, None)?;
        self.validate_tree(&root, &self.locator)?;
        Ok(expected)
    }

    fn validate_tree(&self, root: &Root, path: &Path) -> Result<(), CatalogError> {
        if root.identity() != self.identity()
            || root.stable_path()? != path
            || tree_digest(root)? != self.digest
        {
            return Err(CatalogError::InvalidSource);
        }
        let workflow: noko_workflow::model::AuthoredWorkflow =
            serde_json::from_slice(&root.read_file("workflow.json", 16 * 1024 * 1024)?)?;
        if workflow.id.as_str() != self.workflow_id
            || tree_digest(root)? != self.digest
            || Root::open(path, true, None)?.identity() != self.identity()
        {
            return Err(CatalogError::InvalidSource);
        }
        Ok(())
    }
}

fn tree_digest(root: &Root) -> Result<String, CatalogError> {
    let mut digest = ring::digest::Context::new(&ring::digest::SHA256);
    digest.update(b"noko-consolidation-source-v2\0");
    digest.update(&(root.stat_at("")?.info.mode & 0o7777).to_be_bytes());
    for entry in root.inventory()? {
        let path = entry.path.as_bytes();
        digest.update(&(path.len() as u64).to_be_bytes());
        digest.update(path);
        digest.update(&entry.info.mode.to_be_bytes());
        match entry.info.kind {
            FileKind::Directory => digest.update(&[0]),
            FileKind::Regular => {
                digest.update(&[1]);
                let bytes = root.read_file(&entry.path, u64::MAX - 1)?;
                digest.update(&(bytes.len() as u64).to_be_bytes());
                digest.update(&bytes);
            }
            _ => return Err(CatalogError::InvalidSource),
        }
    }
    let mut out = String::new();
    for byte in digest.finish().as_ref() {
        let _ = write!(out, "{byte:02x}");
    }
    Ok(out)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::catalog::{DirectSource, WorkflowScope};
    use std::{
        fs,
        os::unix::fs::{PermissionsExt, symlink},
    };

    fn query(name: &str) -> WorkflowQuery {
        WorkflowQuery {
            scope: WorkflowScope::Auto,
            name: name.into(),
            origin_id: None,
            include_deactivated: false,
        }
    }
    fn make_flow(path: &std::path::Path, id: &str) {
        fs::create_dir_all(path).unwrap();
        fs::write(
            path.join("workflow.json"),
            format!(r#"{{"id":"{id}","nodes":[]}}"#),
        )
        .unwrap();
        fs::write(path.join("asset"), b"original").unwrap();
    }
    #[test]
    fn configured_witness_authored_direct_round_trip_and_tamper() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let project = base.join("project");
        let home = base.join("home");
        let authored = project.join(".noko/workflows/flow");
        let direct = base.join("direct");
        make_flow(&authored, "authored");
        make_flow(&direct, "direct");
        let registry = MutableRegistry::new(home.join("temporary-workflows"), base.clone());
        let catalog =
            Catalog::new(project, home, registry.clone()).with_direct_sources(vec![DirectSource {
                scope: CatalogScope::Project,
                name: "explicit".into(),
                directory: direct.clone(),
            }]);
        for name in ["flow", "explicit"] {
            let witness = catalog.admit_consolidation_source(&query(name)).unwrap();
            let encoded = serde_json::to_vec(&witness).unwrap();
            let decoded: AdmittedSourceWitness = serde_json::from_slice(&encoded).unwrap();
            decoded.validate(&registry).unwrap();
            let mut wrong_origin = decoded.clone();
            wrong_origin.origin.push('x');
            assert!(wrong_origin.validate(&registry).is_err());
            let mut wrong_locator = decoded.clone();
            wrong_locator.locator = if name == "flow" {
                direct.clone()
            } else {
                authored.clone()
            };
            assert!(wrong_locator.validate(&registry).is_err());
        }
        let witness = catalog.admit_consolidation_source(&query("flow")).unwrap();
        fs::write(authored.join("asset"), b"changed").unwrap();
        assert!(witness.validate(&registry).is_err());
        fs::write(authored.join("asset"), b"original").unwrap();
        fs::set_permissions(authored.join("asset"), fs::Permissions::from_mode(0o600)).unwrap();
        assert!(witness.validate(&registry).is_err());
        fs::rename(&authored, authored.with_extension("old")).unwrap();
        symlink(&direct, &authored).unwrap();
        assert!(witness.validate(&registry).is_err());
    }
    #[test]
    fn configured_mutable_witness_requires_same_registry_and_tree() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let project = base.join("project");
        let home = base.join("home");
        let directory = home.join("temporary-workflows");
        let candidate = base.join("candidate");
        make_flow(&candidate, "sample");
        fs::create_dir_all(&project).unwrap();
        fs::create_dir_all(home.join("history")).unwrap();
        fs::create_dir_all(directory.join(".registry-state/locks")).unwrap();
        fs::create_dir_all(directory.join(".registry-state/transactions")).unwrap();
        for path in [
            directory.join(".registry-state"),
            directory.join(".registry-state/transactions"),
        ] {
            fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let registry = MutableRegistry::with_history_home(
            directory.clone(),
            home.clone(),
            home.join("history"),
        );
        registry
            .register("sample", &candidate, None, &|_| true)
            .unwrap();
        let catalog = Catalog::new(project, home.clone(), registry.clone());
        let witness = catalog
            .admit_consolidation_source(&query("sample"))
            .unwrap();
        assert_eq!(witness.source, CatalogSource::Mutable);
        let decoded: AdmittedSourceWitness =
            serde_json::from_slice(&serde_json::to_vec(&witness).unwrap()).unwrap();
        decoded.validate(&registry).unwrap();
        let wrong = MutableRegistry::new(base.join("wrong"), base.clone());
        fs::create_dir_all(base.join("wrong")).unwrap();
        assert!(decoded.validate(&wrong).is_err());
        fs::write(directory.join("sample/asset"), b"changed").unwrap();
        assert!(decoded.validate(&registry).is_err());
    }
}
