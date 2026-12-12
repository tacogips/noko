//! Resolve a CLI reference into a catalog-selected workflow.
use crate::composition::parents::with_installed_parents;
use noko_registry::{
    catalog::{
        Catalog, CatalogError, CatalogScope, CatalogSource, DirectSource, ResolveError,
        WorkflowQuery, WorkflowScope,
    },
    mutable::MutableRegistry,
};
use noko_workflow::model::WorkflowId;
use std::{
    path::{Path, PathBuf},
    sync::Arc,
};

pub(crate) enum WorkflowRef {
    Path(PathBuf),
    DefinitionDir(PathBuf),
    Registered(String),
}
#[allow(dead_code)]
#[derive(Debug, thiserror::Error)]
pub(crate) enum ResolutionError {
    #[error("unknown workflow")]
    UnknownWorkflow,
    #[error("workflow is deactivated")]
    WorkflowDeactivated,
    #[error("pending package transaction or unsynced package store: {0}")]
    PendingPackageSync(String),
    #[error("ambiguous workflow")]
    Ambiguous,
    #[error("invalid workflow path")]
    InvalidPath,
    #[error("workflow file must be named workflow.json")]
    NotWorkflowJson,
    #[error("workflow catalog error: {0}")]
    Store(String),
    #[error("catalog error: {0}")]
    Catalog(#[from] CatalogError),
}

/// Immutable, guard-verified workflow snapshot loaded from SQLite (`main.workflows` or `temp.ephemeral_workflows`).
#[allow(dead_code)]
#[derive(Debug, Clone)]
pub(crate) struct AdmittedDbSnapshot {
    pub record: noko_store_sqlite::workflows::WorkflowRecord,
    pub assets: Vec<noko_store_sqlite::workflows::WorkflowAsset>,
    pub from_ephemeral: bool,
}

/// Compute the administrative lockfile root for a canonical package store root (`<home>/.noko` for
/// user scope, `<project>` for project scope).
#[must_use]
pub(crate) fn lockfile_root_for(
    scope: noko_store_sqlite::workflows::PackageScope,
    canonical_store_root: &Path,
) -> PathBuf {
    match scope {
        noko_store_sqlite::workflows::PackageScope::User => canonical_store_root.to_path_buf(),
        noko_store_sqlite::workflows::PackageScope::Project => canonical_store_root
            .parent()
            .map_or_else(|| canonical_store_root.to_path_buf(), Path::to_path_buf),
    }
}

/// Build caller visibility for the current working directory and requested package scope.
#[allow(dead_code)]
#[must_use]
pub(crate) fn caller_visibility_for(
    cwd: &Path,
    scope: Option<noko_store_sqlite::workflows::PackageScope>,
) -> noko_store_sqlite::workflows::CallerVisibility {
    let project_store_root = std::fs::canonicalize(cwd)
        .ok()
        .map(|root| root.join(".noko").to_string_lossy().into_owned());
    noko_store_sqlite::workflows::CallerVisibility {
        project_store_root,
        requested_scope: scope,
    }
}

/// Resolve an active workflow strictly from SQLite under the D39 §5.2.4 guarded package reader fence.
#[allow(dead_code)]
pub(crate) fn resolve_db_workflow(
    ctx: &crate::composition::Composition,
    store: &crate::composition::session_store::LocalSessionStore,
    id: &str,
    scope: Option<noko_store_sqlite::workflows::PackageScope>,
    include_ephemeral: bool,
) -> Result<AdmittedDbSnapshot, ResolutionError> {
    use noko_store_sqlite::workflows::{
        WorkflowSourceKind, lookup_visible_workflow, lookup_with_ephemeral_overlay,
        read_assets_with_ephemeral_overlay, read_package_sync_state, read_workflow_assets,
    };

    let visibility = caller_visibility_for(&ctx.cwd, scope);

    if include_ephemeral {
        let ephemeral: Result<Option<AdmittedDbSnapshot>, noko_session::StoreError> =
            store.store.transaction(|tx| {
                let conn = tx.connection();
                match lookup_with_ephemeral_overlay(conn, id, &visibility) {
                    Ok(Some((record, true))) => {
                        let assets = read_assets_with_ephemeral_overlay(
                            conn,
                            &record.id,
                            record.revision,
                            true,
                        )
                        .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                        Ok(Some(AdmittedDbSnapshot {
                            record,
                            assets,
                            from_ephemeral: true,
                        }))
                    }
                    Ok(_) => Ok(None),
                    Err(e) => Err(noko_session::StoreError::Backend(e.to_string())),
                }
            });
        if let Some(snapshot) = ephemeral.map_err(|e| ResolutionError::Store(e.to_string()))? {
            if !snapshot.record.active {
                return Err(ResolutionError::WorkflowDeactivated);
            }
            return Ok(snapshot);
        }
    }

    let initial = lookup_visible_workflow(&store.store, id, &visibility)
        .map_err(|e| ResolutionError::Store(e.to_string()))?
        .ok_or(ResolutionError::UnknownWorkflow)?;
    if !initial.active {
        return Err(ResolutionError::WorkflowDeactivated);
    }

    // User-owned rows are completely independent of package guards and package journals.
    if initial.source_kind == WorkflowSourceKind::User {
        let assets = read_workflow_assets(&store.store, &initial.id, initial.revision)
            .map_err(|e| ResolutionError::Store(e.to_string()))?;
        return Ok(AdmittedDbSnapshot {
            record: initial,
            assets,
            from_ephemeral: false,
        });
    }

    // Package-owned row: acquire StoreGuard::shared via InstalledReader, then re-read row +
    // package_sync_state + workflow_assets while holding the shared guard, and release immediately.
    let expected_owner = initial.package_owner().ok_or_else(|| {
        ResolutionError::Store("package workflow row missing owner metadata".into())
    })?;
    let store_root = PathBuf::from(&expected_owner.store_root);
    let reader = noko_pkg::installed::InstalledReader::new(
        store_root.join("packages"),
        lockfile_root_for(expected_owner.scope, &store_root),
    );
    let snapshot: Result<AdmittedDbSnapshot, ResolutionError> = reader
        .with_shared_guard_and_lock_digest(|_guard, observed_lock_digest| {
            let result = (|| -> Result<AdmittedDbSnapshot, ResolutionError> {
                let rechecked = lookup_visible_workflow(&store.store, id, &visibility)
                    .map_err(|e| ResolutionError::Store(e.to_string()))?
                    .ok_or(ResolutionError::UnknownWorkflow)?;
                if !rechecked.active {
                    return Err(ResolutionError::WorkflowDeactivated);
                }
                let actual_owner = rechecked.package_owner().ok_or_else(|| {
                    ResolutionError::PendingPackageSync("workflow owner changed during read".into())
                })?;
                if !actual_owner.same_identity(&expected_owner) {
                    return Err(ResolutionError::PendingPackageSync(
                        "workflow owner changed during guarded read".into(),
                    ));
                }
                let sync_state =
                    read_package_sync_state(&store.store, actual_owner.scope, &actual_owner.store_root)
                        .map_err(|e| ResolutionError::Store(e.to_string()))?
                        .ok_or_else(|| {
                            ResolutionError::PendingPackageSync(
                                "package store not synced to database; run 'noko package sync'"
                                    .into(),
                            )
                        })?;
                if observed_lock_digest != Some(sync_state.lock_digest.as_str()) {
                    return Err(ResolutionError::PendingPackageSync(
                        "package store lock digest does not match database sync state; run 'noko package sync'".into(),
                    ));
                }
                let assets = read_workflow_assets(&store.store, &rechecked.id, rechecked.revision)
                    .map_err(|e| ResolutionError::Store(e.to_string()))?;
                Ok(AdmittedDbSnapshot {
                    record: rechecked,
                    assets,
                    from_ephemeral: false,
                })
            })();
            Ok(result)
        })
        .map_err(|err| ResolutionError::PendingPackageSync(err.to_string()))?;
    snapshot
}
pub(crate) struct ResolvedCatalog {
    pub catalog: Arc<Catalog>,
    pub name: String,
    pub origin: String,
    pub id: WorkflowId,
}

pub(crate) fn classify(reference: &str, definition_dir: Option<&Path>, cwd: &Path) -> WorkflowRef {
    let path = Path::new(reference);
    if cwd.join(path).exists() || reference.contains('/') || reference.ends_with(".json") {
        WorkflowRef::Path(path.to_owned())
    } else if let Some(dir) = definition_dir {
        WorkflowRef::DefinitionDir(dir.join(reference))
    } else {
        WorkflowRef::Registered(reference.to_owned())
    }
}
pub(crate) fn resolve(
    reference: WorkflowRef,
    cwd: &Path,
    app_root: &Path,
    scope: WorkflowScope,
) -> Result<ResolvedCatalog, ResolutionError> {
    let home = app_root.join("workflows");
    let registry = MutableRegistry::new(home.join("temporary-workflows"), app_root.join("tmp"));
    let mut catalog =
        with_installed_parents(Catalog::new(cwd.to_owned(), home, registry), app_root, cwd);
    let direct = match reference {
        WorkflowRef::Path(path) | WorkflowRef::DefinitionDir(path) => {
            let path = if path.is_absolute() {
                path
            } else {
                cwd.join(path)
            };
            if path.extension().is_some_and(|ext| ext == "json")
                && path.file_name().is_none_or(|name| name != "workflow.json")
            {
                return Err(ResolutionError::NotWorkflowJson);
            }
            let dir = if path.is_file() {
                if path.file_name().is_none_or(|name| name != "workflow.json") {
                    return Err(ResolutionError::NotWorkflowJson);
                }
                path.parent()
                    .ok_or(ResolutionError::InvalidPath)?
                    .to_owned()
            } else {
                path
            };
            if !dir.is_dir() || !dir.join("workflow.json").is_file() {
                return Err(ResolutionError::InvalidPath);
            }
            let dir = dir
                .canonicalize()
                .map_err(|_| ResolutionError::InvalidPath)?;
            let name = dir
                .file_name()
                .and_then(|s| s.to_str())
                .ok_or(ResolutionError::InvalidPath)?
                .to_owned();
            // A direct definition has its own project catalog: unrelated project
            // registrations and sibling definition directories are not authority.
            let direct_home = app_root.join("workflows");
            let direct_registry = MutableRegistry::new(
                direct_home.join("temporary-workflows"),
                app_root.join("tmp"),
            );
            // Installed parents come from the user scope root, whichever directory
            // holds the definition.
            let direct_catalog = Catalog::new(dir.clone(), direct_home, direct_registry)
                .with_direct_sources(vec![DirectSource {
                    scope: CatalogScope::Project,
                    name: name.clone(),
                    directory: dir,
                }]);
            catalog = with_installed_parents(direct_catalog, app_root, cwd);
            Some(name)
        }
        WorkflowRef::Registered(name) => {
            let entry = catalog
                .resolve(&WorkflowQuery {
                    scope,
                    name: name.clone(),
                    origin_id: None,
                    include_deactivated: false,
                })
                .map_err(map_catalog_error)?;
            let id =
                WorkflowId::new(&entry.workflow_id).map_err(|_| ResolutionError::InvalidPath)?;
            return Ok(ResolvedCatalog {
                catalog: Arc::new(catalog),
                name,
                origin: entry.candidate.origin_id,
                id,
            });
        }
    };
    let name = direct.ok_or(ResolutionError::InvalidPath)?;
    let entry = catalog
        .list()?
        .into_iter()
        .find(|e| e.source == CatalogSource::Direct && e.candidate.workflow_name == name)
        .ok_or(ResolutionError::UnknownWorkflow)?;
    let id = WorkflowId::new(&entry.workflow_id).map_err(|_| ResolutionError::InvalidPath)?;
    Ok(ResolvedCatalog {
        catalog: Arc::new(catalog),
        name,
        origin: entry.candidate.origin_id,
        id,
    })
}

fn map_catalog_error(error: CatalogError) -> ResolutionError {
    match error {
        CatalogError::Resolve(ResolveError::NotFound) => ResolutionError::UnknownWorkflow,
        CatalogError::Resolve(ResolveError::AmbiguousBinding) => ResolutionError::Ambiguous,
        other => ResolutionError::Catalog(other),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn resolve_path_dir_and_definition_dir() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let dir = root.join("example");
        std::fs::create_dir(&dir).unwrap();
        std::fs::write(dir.join("workflow.json"), r#"{"id":"example","nodes":[]}"#).unwrap();
        let unrelated = root.join(".noko/workflows/unrelated");
        std::fs::create_dir_all(&unrelated).unwrap();
        std::fs::write(
            unrelated.join("workflow.json"),
            r#"{"id":"unrelated","nodes":[]}"#,
        )
        .unwrap();
        for reference in [
            WorkflowRef::Path(dir.clone()),
            WorkflowRef::DefinitionDir(dir),
        ] {
            let selected = resolve(reference, &root, &root, WorkflowScope::Auto).unwrap();
            assert_eq!(selected.id.as_str(), "example");
            assert!(
                selected
                    .catalog
                    .resolve(&WorkflowQuery {
                        name: "unrelated".into(),
                        scope: WorkflowScope::Project,
                        origin_id: None,
                        include_deactivated: false,
                    })
                    .is_err()
            );
        }
    }
    #[test]
    fn resolve_unknown_is_error() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        assert!(matches!(
            resolve(
                WorkflowRef::Registered("unknown".into()),
                &root,
                &root,
                WorkflowScope::Auto
            ),
            Err(ResolutionError::UnknownWorkflow)
        ));
    }
    #[test]
    fn classify_precedence_and_resolution_errors() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        std::fs::create_dir(root.join("existing")).unwrap();
        let definitions = root.join("definitions");
        for (reference, expected_path) in [
            ("existing", true),
            ("nested/missing", true),
            ("other.json", true),
            ("named", false),
        ] {
            let actual = classify(reference, Some(&definitions), root);
            if expected_path {
                assert!(
                    matches!(actual, WorkflowRef::Path(ref path) if path == Path::new(reference))
                );
            } else {
                assert!(
                    matches!(actual, WorkflowRef::DefinitionDir(ref path) if path == &definitions.join(reference))
                );
            }
        }
        assert!(
            matches!(classify("named", None, root), WorkflowRef::Registered(name) if name == "named")
        );
        std::fs::write(root.join("other.json"), "{}").unwrap();
        assert!(matches!(
            resolve(
                WorkflowRef::Path("other.json".into()),
                root,
                root,
                WorkflowScope::Auto
            ),
            Err(ResolutionError::NotWorkflowJson)
        ));
        assert!(matches!(
            map_catalog_error(CatalogError::Resolve(ResolveError::AmbiguousBinding)),
            ResolutionError::Ambiguous
        ));
    }
}
