//! Whole-tree publication of a validated authored definition.
use super::{DefinitionLifecycleStore, DefinitionService, EditError};
use crate::definition::document::valid_path;
use noko_fsafe::{FsafeError, Root, SyncMode};
use std::collections::BTreeSet;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExportFile {
    pub path: String,
    pub content: String,
}

/// Publish a complete replacement to an already pinned, authorized source.
/// Implementations must preserve unrelated files and atomically apply the whole
/// authored change, or preserve the original tree on any returned error.
pub trait AtomicSourceExporter {
    fn replace_authored(&self, source: &Root, files: &[ExportFile]) -> Result<(), ExportError>;
}

pub enum ExportTarget<'a> {
    Files,
    NewDirectory {
        parent: &'a Root,
        name: &'a str,
    },
    ExistingSource {
        source: &'a Root,
        overwrite: bool,
        transaction: &'a dyn AtomicSourceExporter,
    },
}

#[derive(Debug, thiserror::Error)]
pub enum ExportError {
    #[error("invalid export destination or document")]
    Invalid,
    #[error("definition revision unavailable: {0:?}")]
    Edit(EditError),
    #[error("export filesystem error: {0}")]
    Filesystem(#[from] FsafeError),
    #[error("the complete export was published, but its parent sync failed: {0}")]
    PublishedNotSynced(#[source] FsafeError),
}

impl<S: DefinitionLifecycleStore> DefinitionService<S> {
    /// Return authored files, publish a complete new tree, or transact an existing source overwrite.
    pub fn export(
        &self,
        version_id: Option<&str>,
        target: ExportTarget<'_>,
    ) -> Result<Vec<ExportFile>, ExportError> {
        let document = self
            .state()
            .and_then(|state| state.document(version_id))
            .map_err(ExportError::Edit)?;
        let files: Vec<_> = document
            .authored_files
            .into_iter()
            .map(|(path, content)| ExportFile { path, content })
            .collect();
        match target {
            ExportTarget::Files => {}
            ExportTarget::NewDirectory { parent, name } => {
                publish_new(parent, name, &files, |parent| {
                    parent.sync_dir(SyncMode::StandardFsync)
                })?;
            }
            ExportTarget::ExistingSource {
                source,
                overwrite,
                transaction,
            } => {
                if !overwrite {
                    return Err(ExportError::Invalid);
                }
                source.require_identity()?;
                transaction.replace_authored(source, &files)?;
            }
        }
        Ok(files)
    }
}

fn publish_new(
    parent: &Root,
    name: &str,
    files: &[ExportFile],
    sync_parent: impl FnOnce(&Root) -> Result<(), FsafeError>,
) -> Result<(), ExportError> {
    if !valid_path(name) || name.contains('/') {
        return Err(ExportError::Invalid);
    }
    let temporary = format!(".definition-export-{}", uuid::Uuid::new_v4());
    parent.mkdir_at(&temporary, 0o700)?;
    let mut published = false;
    let result = (|| -> Result<(), ExportError> {
        let stage = parent.open_dir(&temporary)?;
        let scratch_name = format!(".definition-export-leaf-{}", uuid::Uuid::new_v4());
        stage.mkdir_at(&scratch_name, 0o700)?;
        let scratch = stage.open_dir(&scratch_name)?;
        let mut directories = BTreeSet::new();
        for file in files {
            let mut prefix = String::new();
            let (directory, leaf) = file.path.rsplit_once('/').unwrap_or(("", &file.path));
            if !directory.is_empty() {
                for part in directory.split('/') {
                    if !prefix.is_empty() {
                        prefix.push('/');
                    }
                    prefix.push_str(part);
                    if directories.insert(prefix.clone()) {
                        ensure_directory(&stage, &prefix)?;
                    }
                }
            }
            scratch.write_atomic(leaf, file.content.as_bytes(), 0o600)?;
            // The destination filesystem decides whether two spellings alias.
            stage.rename_exclusive(&format!("{scratch_name}/{leaf}"), &file.path)?;
        }
        stage.remove_sealed_tree(&scratch_name)?;
        stage.sync_tree("", SyncMode::StandardFsync)?;
        parent.rename_exclusive(&temporary, name)?;
        published = true;
        sync_parent(parent).map_err(ExportError::PublishedNotSynced)?;
        Ok(())
    })();
    if !published {
        parent.remove_sealed_tree(&temporary)?;
    }
    result
}

fn ensure_directory(stage: &Root, path: &str) -> Result<(), FsafeError> {
    match stage.mkdir_at(path, 0o700) {
        Ok(()) => return Ok(()),
        Err(FsafeError::AlreadyExists) => {}
        Err(FsafeError::Io { ref source, .. })
            if source.kind() == std::io::ErrorKind::AlreadyExists => {}
        Err(error) => return Err(error),
    }
    // Aliased parent spellings can share a directory if the leaves are distinct.
    stage.open_dir(path)?;
    Ok(())
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use noko_fsafe::FaultPoint;

    #[test]
    fn definition_export_reports_a_complete_tree_when_final_sync_is_unconfirmed() {
        let directory = tempfile::tempdir().unwrap();
        let parent = Root::open(&directory.path().canonicalize().unwrap(), true, None).unwrap();
        let files = [
            ExportFile {
                path: "workflow.json".into(),
                content: "definition".into(),
            },
            ExportFile {
                path: "nested/asset.txt".into(),
                content: "asset".into(),
            },
        ];
        let result = publish_new(&parent, "published", &files, |parent| {
            assert!(parent.open_dir("published").is_ok());
            Err(FsafeError::FaultInjected(
                FaultPoint::BeforeDirSync,
                "parent".into(),
            ))
        });
        assert!(matches!(result, Err(ExportError::PublishedNotSynced(_))));
        assert_eq!(parent.names_at("").unwrap(), ["published"]);
        let output = parent.open_dir("published").unwrap();
        for file in files {
            assert_eq!(
                output.read_file(&file.path, 1024).unwrap(),
                file.content.as_bytes()
            );
        }
    }
}
