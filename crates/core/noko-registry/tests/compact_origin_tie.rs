#![cfg(unix)]

use noko_fsafe::Root;
use noko_registry::{
    IntegrityStatus, PackageKind, PackageManifestView, WorkflowEntry,
    catalog::{Catalog, CatalogError, CatalogPackage, CatalogScope, PackageReader, ResolveError},
    compact::{CompactStorageError, SpecialistCatalog, closure_revision},
    mutable::MutableRegistry,
};
use std::{
    fs,
    path::PathBuf,
    sync::{Arc, Mutex},
};

const WORKFLOW: &[u8] = br#"{"id":"shared","nodes":[]}"#;

struct Reader {
    revision: String,
    lock: Mutex<()>,
}

impl PackageReader for Reader {
    fn read_verified(
        &self,
        _package: &CatalogPackage,
        _workflow_id: &str,
    ) -> Result<Vec<u8>, CatalogError> {
        panic!("Compact package cards require whole-installation verification");
    }

    fn with_verified_installation(
        &self,
        package: &CatalogPackage,
        workflow_id: &str,
        visit: &mut dyn FnMut(&Root) -> Result<(), CatalogError>,
    ) -> Result<(), CatalogError> {
        assert_eq!(workflow_id, "shared");
        let _held = self.lock.lock().unwrap();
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
fn compact_unknown_origin_blocks_automatic_same_rank_selection_in_both_hash_orders() {
    let tmp = tempfile::tempdir().unwrap();
    let base = tmp.path().canonicalize().unwrap();
    let home = base.join("home");
    let project = base.join("project");
    fs::create_dir(&project).unwrap();
    let packages = ["alpha", "beta", "gamma"].map(|name| {
        let root = base.join(name);
        let workflow = root.join("flow");
        fs::create_dir_all(&workflow).unwrap();
        fs::write(workflow.join("workflow.json"), WORKFLOW).unwrap();
        CatalogPackage {
            scope: CatalogScope::Project,
            root,
            manifest: PackageManifestView {
                name: name.into(),
                version: "1".into(),
                kind: PackageKind::Workflow,
                workflows: vec![WorkflowEntry {
                    id: "shared".into(),
                    path: PathBuf::from("flow"),
                }],
                integrity: IntegrityStatus::Verified,
                plugin_actions: vec![],
            },
        }
    });
    let configure = |packages| {
        Catalog::new(
            project.clone(),
            home.clone(),
            MutableRegistry::new(home.join("temporary-workflows"), base.clone()),
        )
        .with_packages(packages)
    };
    let mut observed = configure(packages.to_vec()).list().unwrap();
    observed.sort_by(|a, b| a.candidate.origin_id.cmp(&b.candidate.origin_id));
    let [first, surviving, last] = observed.as_slice() else {
        panic!("expected three independent package origins");
    };
    let package_for = |name: &str| {
        packages
            .iter()
            .find(|package| package.manifest.name == name)
            .unwrap()
            .clone()
    };
    let retained = package_for(&surviving.candidate.workflow_name);
    let reader = Arc::new(Reader {
        revision: closure_revision(&retained.root).unwrap(),
        lock: Mutex::new(()),
    });
    let mut results = Vec::new();
    for missing in [first, last] {
        let absent = package_for(&missing.candidate.workflow_name);
        fs::remove_dir_all(&absent.root).unwrap();
        // This fresh catalog has no authoritative origin for the absent path.
        // The configured spelling is unchanged, so its former hash is also
        // the hash the old automatic tie-break would infer from the path.
        let catalog = configure(vec![retained.clone(), absent]).with_package_reader(reader.clone());
        let cards = SpecialistCatalog::refresh(&catalog, &project).unwrap();
        assert_eq!(cards.len(), 1);
        assert_eq!(cards[0].card.origin_id, surviving.candidate.origin_id);
        assert_eq!(
            SpecialistCatalog::select(
                &catalog,
                &project,
                "shared",
                Some(&surviving.candidate.origin_id),
            )
            .unwrap(),
            cards[0]
        );
        assert!(matches!(
            SpecialistCatalog::select(
                &catalog,
                &project,
                "shared",
                Some(&missing.candidate.origin_id),
            ),
            Err(CompactStorageError::Registry(CatalogError::Resolve(
                ResolveError::InvalidOrigin
            )))
        ));
        let automatic = SpecialistCatalog::select(&catalog, &project, "shared", None);
        assert_eq!(SpecialistCatalog::list(&project).unwrap(), cards);
        results.push((catalog, automatic));
    }
    for (_, automatic) in &results {
        assert!(
            matches!(automatic, Err(CompactStorageError::StaleCard)),
            "{automatic:?}"
        );
    }

    let authored = project.join(".noko/workflows/preferred");
    fs::create_dir_all(&authored).unwrap();
    fs::write(authored.join("workflow.json"), WORKFLOW).unwrap();
    for (catalog, _) in results {
        SpecialistCatalog::refresh(&catalog, &project).unwrap();
        let selected = SpecialistCatalog::select(&catalog, &project, "shared", None).unwrap();
        assert_eq!(selected.workflow_name, "preferred");
    }
}
