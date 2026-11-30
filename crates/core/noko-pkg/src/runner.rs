//! Package workflow execution through a consumer-supplied executor.

use std::{
    cell::Cell,
    path::{Path, PathBuf},
};

use noko_fsafe::{Container, FileKind, FsafeError, Identity, Root};
use noko_registry::{
    PackageManifestView,
    bundle::{
        loader::BundleReader,
        noderef::{NodeRefError, SharedNodeSource},
        resolved::{BundleError, BundleSource, ResolvedBundle, load_bundle, materialize_payload},
    },
    catalog::CatalogScope,
};
use serde_json::Value;

use crate::{
    archive::extract_package_archive, installed::InstalledReader, integrity::inspect_pinned_package,
};

/// Package location selected explicitly by the caller.
pub enum PackageSource<'a> {
    Installed {
        name: &'a str,
        reader: &'a InstalledReader,
        scope: CatalogScope,
    },
    Directory(&'a Path),
    Archive(&'a Path),
}

/// Explicit workflow selection and command options.
#[derive(Debug, Default)]
pub struct RunOptions {
    pub workflow: Option<String>,
    pub scope: Option<String>,
    pub dry_run: bool,
}

/// Execution environment supplied by the host.
#[derive(Debug)]
pub struct RunEnvironment {
    pub working_directory: PathBuf,
}

/// Consumer result from a live workflow run.
#[derive(Debug)]
pub struct WorkflowRunOutcome {
    pub session_id: Option<String>,
    pub exit_code: Option<i32>,
}

/// Host-owned execution implementation; invoked synchronously while the admitted tree is pinned.
pub trait WorkflowExecutor {
    fn run_package_workflow(
        &mut self,
        bundle: &ResolvedBundle,
        options: &RunOptions,
        environment: &RunEnvironment,
    ) -> Result<WorkflowRunOutcome, String>;
}

/// Command result, including an optional live session identifier.
#[derive(Debug)]
pub struct RunResult {
    pub exit_code: i32,
    pub run_session_id: Option<String>,
    pub error: Option<String>,
}

impl RunResult {
    fn failure(error: impl ToString) -> Self {
        Self {
            exit_code: 1,
            run_session_id: None,
            error: Some(error.to_string()),
        }
    }
}

/// Explicit host authorization and pinned sources for external dependencies.
pub trait ExternalResolver: SharedNodeSource {
    /// Authorize and open an external parent workflow from its retained snapshot.
    fn parent(&self, workflow_id: &str) -> Result<BundleSource, BundleError>;
}

struct PackageNodes<'a> {
    root: &'a Root,
    view: &'a PackageManifestView,
    external: Option<&'a dyn ExternalResolver>,
}
impl SharedNodeSource for PackageNodes<'_> {
    fn check_activation(&self, workflow: &str) -> Result<(), NodeRefError> {
        match self
            .view
            .workflows
            .iter()
            .filter(|item| item.id == workflow)
            .count()
        {
            1 => Ok(()),
            0 => self
                .external
                .ok_or_else(|| NodeRefError::Source("external workflow not authorized".into()))?
                .check_activation(workflow),
            _ => Err(NodeRefError::Source("ambiguous package workflow".into())),
        }
    }
    fn load_node(&self, workflow: &str, node_id: &str) -> Result<Value, NodeRefError> {
        if !self.view.workflows.iter().any(|item| item.id == workflow) {
            return self
                .external
                .ok_or_else(|| NodeRefError::Source("external workflow not authorized".into()))?
                .load_node(workflow, node_id);
        }
        let read = || -> Result<Value, Box<dyn std::error::Error>> {
            let mut entries = self
                .view
                .workflows
                .iter()
                .filter(|item| item.id == workflow);
            let entry = entries.next().ok_or("missing workflow")?;
            if entries.next().is_some() {
                return Err("ambiguous workflow".into());
            }
            let relative = entry.path.to_str().ok_or("invalid path")?;
            let dir = if relative.is_empty() || relative == "." {
                Root::open(&self.root.stable_path()?, true, None)?
            } else {
                self.root.open_dir(relative)?
            };
            let reader = BundleReader::Disk(dir);
            let document = reader.workflow(16 * 1024 * 1024)?;
            if document.id.as_str() != workflow {
                return Err("workflow identity mismatch".into());
            }
            let mut nodes = document
                .node_registry
                .iter()
                .chain(&document.nodes)
                .filter(|node| node.id.as_str() == node_id);
            let node = nodes.next().ok_or("missing node")?;
            if nodes.next().is_some() {
                return Err("ambiguous node".into());
            }
            if let noko_workflow::model::NodeKind::Registry(reference) = &node.kind {
                if reference.node_file.is_some() && reference.node_ref.is_some() {
                    return Err("conflicting node sources".into());
                }
                if let Some(file) = &reference.node_file {
                    return Ok(serde_json::from_slice(
                        &reader.read(file, 16 * 1024 * 1024)?,
                    )?);
                }
            }
            Ok(serde_json::to_value(&node.kind)?)
        };
        read().map_err(|error| NodeRefError::Source(error.to_string()))
    }
    fn materialize_node(&self, workflow: &str, mut node: Value) -> Result<Value, NodeRefError> {
        let mut entries = self
            .view
            .workflows
            .iter()
            .filter(|item| item.id == workflow);
        let Some(entry) = entries.next() else {
            return self
                .external
                .ok_or_else(|| NodeRefError::Source("external workflow not authorized".into()))?
                .materialize_node(workflow, node);
        };
        if entries.next().is_some() {
            return Err(NodeRefError::Source("ambiguous workflow".into()));
        }
        let path = entry
            .path
            .to_str()
            .ok_or_else(|| NodeRefError::Source("invalid workflow path".into()))?;
        let source =
            bundle_source(self.root, path).map_err(|e| NodeRefError::Source(e.to_string()))?;
        materialize_payload(&mut node, &source, 16 * 1024 * 1024)
            .map_err(|e| NodeRefError::Source(e.to_string()))?;
        Ok(node)
    }
}

fn execute(
    root: &Root,
    view: PackageManifestView,
    options: &RunOptions,
    env: &RunEnvironment,
    executor: &mut impl WorkflowExecutor,
    external: Option<&dyn ExternalResolver>,
) -> Result<RunResult, String> {
    let inspection = inspect_pinned_package(root).map_err(|e| e.to_string())?;
    if let Some((_, workflow)) = &inspection.manifests().workflow {
        workflow
            .require_execution_supported()
            .map_err(|e| e.to_string())?;
    }
    if inspection.declared_checksum_matches() == Some(false)
        || !inspection.action_payloads_covered()
    {
        return Err("package integrity mismatch".into());
    }
    let matches: Vec<_> = view
        .workflows
        .iter()
        .filter(|w| options.workflow.as_ref().is_none_or(|id| id == &w.id))
        .collect();
    let [selected] = matches.as_slice() else {
        return Err("workflow selection missing or ambiguous".into());
    };
    let relative = selected.path.to_str().ok_or("invalid workflow path")?;
    let source = bundle_source(root, relative).map_err(|e| e.to_string())?;
    let bundle = load_bundle(
        source,
        None,
        Some(view.clone()),
        16 * 1024 * 1024,
        &PackageNodes {
            root,
            view: &view,
            external,
        },
        |id| {
            let mut found = view.workflows.iter().filter(|w| w.id == id.as_str());
            let Some(parent) = found.next() else {
                return external
                    .ok_or(BundleError::InvalidPayload)?
                    .parent(id.as_str());
            };
            if found.next().is_some() {
                return Err(BundleError::InvalidPayload);
            }
            let path = parent.path.to_str().ok_or(BundleError::InvalidPayload)?;
            Ok(bundle_source(root, path)?)
        },
    )
    .map_err(|e| e.to_string())?;
    if options.dry_run {
        return Ok(RunResult {
            exit_code: 0,
            run_session_id: None,
            error: None,
        });
    }
    let outcome = executor.run_package_workflow(&bundle, options, env)?;
    Ok(RunResult {
        exit_code: outcome.exit_code.unwrap_or(1),
        run_session_id: outcome.session_id,
        error: None,
    })
}

fn bundle_source(
    root: &Root,
    relative: &str,
) -> Result<BundleSource, noko_registry::bundle::loader::LoadError> {
    if relative.is_empty() || relative == "." {
        BundleSource::direct(&root.stable_path()?)
    } else {
        BundleSource::pinned(root, relative)
    }
}

struct Temporary(Option<Container>, Cell<Option<Identity>>);

impl Temporary {
    fn new(parent: &Root, prefix: &str) -> Result<Self, FsafeError> {
        let stage = Self(
            Some(Container::create(&parent.stable_path()?, prefix)?),
            Cell::new(None),
        );
        stage.require_at(parent)?;
        Ok(stage)
    }

    fn container(&self) -> &Container {
        self.0
            .as_ref()
            .expect("temporary container held through use")
    }

    fn name(&self) -> Result<&str, FsafeError> {
        self.container()
            .path()
            .file_name()
            .and_then(|name| name.to_str())
            .ok_or(FsafeError::InvalidPath)
    }

    fn require_at(&self, parent: &Root) -> Result<(), FsafeError> {
        let container = self.container();
        container.require_identity()?;
        let actual = parent.stat_at(self.name()?)?.info;
        if actual.kind != FileKind::Directory || actual.identity != container.root().identity() {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(())
    }

    fn capture(&self, source: &Root) -> Result<Root, FsafeError> {
        let container = self.container();
        container.require_identity()?;
        let scratch = Self::new(container.root(), "capture-")?;
        // copy_tree may create the destination before returning an error.
        // Keep it inside a freshly allocated private container until complete.
        let copied = source.copy_tree("", scratch.container().root(), "package");
        scratch.require_at(container.root())?;
        scratch.1.set(package_identity(scratch.container().root())?);
        copied?;

        let snapshot = scratch.container().root().open_dir("package")?;
        if scratch.1.get() != Some(snapshot.identity()) {
            return Err(FsafeError::IdentityChanged);
        }
        container.require_identity()?;
        scratch.require_at(container.root())?;
        let from = format!("{}/package", scratch.name()?);
        container.root().rename_exclusive(&from, "package")?;
        self.1.set(Some(snapshot.identity()));
        scratch.1.set(None);
        if package_identity(container.root())? != self.1.get() {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(snapshot)
    }
}

fn package_identity(root: &Root) -> Result<Option<Identity>, FsafeError> {
    match root.stat_at("package") {
        Ok(entry) if entry.info.kind == FileKind::Directory => Ok(Some(entry.info.identity)),
        Ok(_) => Err(FsafeError::NotDirectory),
        Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
            Ok(None)
        }
        Err(error) => Err(error),
    }
}

impl Drop for Temporary {
    fn drop(&mut self) {
        if let Some(container) = self.0.take()
            && container.require_identity().is_ok()
        {
            let Ok(current) = package_identity(container.root()) else {
                return;
            };
            if current != self.1.get() {
                return;
            }
            if current.is_some() && container.root().remove_sealed_tree("package").is_err() {
                return;
            }
            let _ = container.destroy();
        }
    }
}

fn temporary_parent(wd: &Path) -> Result<Root, String> {
    let mut root = Root::open(wd, true, None).map_err(|e| e.to_string())?;
    for name in [".noko", "tmp", "nokopkg"] {
        if !root
            .names_at("")
            .map_err(|e| e.to_string())?
            .iter()
            .any(|entry| entry == name)
        {
            root.mkdir_at(name, 0o700).map_err(|e| e.to_string())?;
        }
        root = root.open_dir(name).map_err(|e| e.to_string())?;
        let info = root.stat_at("").map_err(|e| e.to_string())?.info;
        if info.uid != noko_fsafe::current_euid() || info.mode & 0o022 != 0 {
            return Err("unsafe temporary parent".into());
        }
    }
    let info = root.stat_at("").map_err(|e| e.to_string())?.info;
    if info.mode & 0o077 != 0 {
        return Err("temporary package directory is not private".into());
    }
    Ok(root)
}

fn run_inner(
    source: PackageSource<'_>,
    options: &RunOptions,
    env: &RunEnvironment,
    executor: &mut impl WorkflowExecutor,
    external: Option<&dyn ExternalResolver>,
) -> Result<RunResult, String> {
    match source {
        PackageSource::Installed {
            name,
            reader,
            scope,
        } => {
            // Admission selects the scope, then the lock-bound callback captures the
            // exact verified root before any workflow can execute.
            let package = reader.inspect(name, scope).map_err(|e| e.to_string())?;
            let parent = temporary_parent(&env.working_directory)?;
            let temp = Temporary::new(&parent, "p").map_err(|e| e.to_string())?;
            let container = temp.container();
            let captured = reader
                .with_plugin_package(name, |root, entry, inspection| {
                    let capture = || -> Result<_, String> {
                        let expected = entry.trusted_digest().map_err(|e| e.to_string())?;
                        let snapshot = temp.capture(root).map_err(|e| e.to_string())?;
                        let copied =
                            inspect_pinned_package(&snapshot).map_err(|e| e.to_string())?;
                        if copied.digest() != inspection.digest() || copied.digest() != expected {
                            return Err("installed package changed during capture".into());
                        }
                        let view = copied
                            .registry_view(Some(expected))
                            .map_err(|e| e.to_string())?;
                        if view.integrity != noko_registry::IntegrityStatus::Verified
                            || view.name != package.manifest.name
                        {
                            return Err("installed package capture is not verified".into());
                        }
                        container
                            .root()
                            .seal_execution_readonly("package")
                            .map_err(|e| e.to_string())?;
                        Ok((snapshot, view))
                    };
                    Ok::<_, crate::installed::InstalledError>(capture())
                })
                .map_err(|e| e.to_string())?
                .ok_or("installed package absent")??;
            execute(&captured.0, captured.1, options, env, executor, external)
        }
        PackageSource::Directory(path) => {
            let parent = temporary_parent(&env.working_directory)?;
            let temp = Temporary::new(&parent, "p").map_err(|e| e.to_string())?;
            let container = temp.container();
            let source = Root::open(path, true, None).map_err(|e| e.to_string())?;
            let before = inspect_pinned_package(&source).map_err(|e| e.to_string())?;
            let snapshot = temp.capture(&source).map_err(|e| e.to_string())?;
            let captured = inspect_pinned_package(&snapshot).map_err(|e| e.to_string())?;
            let after = inspect_pinned_package(&source).map_err(|e| e.to_string())?;
            if before.digest() != captured.digest() || before.digest() != after.digest() {
                return Err("package changed during capture".into());
            }
            let view = captured.registry_view(None).map_err(|e| e.to_string())?;
            container
                .root()
                .seal_execution_readonly("package")
                .map_err(|e| e.to_string())?;
            execute(&snapshot, view, options, env, executor, external)
        }
        PackageSource::Archive(path) => {
            if !matches!(
                path.extension().and_then(|v| v.to_str()),
                Some("nokopkg" | "rielapkg" | "zip")
            ) {
                return Err("unsupported archive extension".into());
            }
            let parent = temporary_parent(&env.working_directory)?;
            let temp = Temporary::new(&parent, "p").map_err(|e| e.to_string())?;
            let container = temp.container();
            let destination = container.path().join("package");
            let package_path =
                extract_package_archive(path, &destination).map_err(|e| e.to_string())?;
            temp.1.set(Some(
                container
                    .root()
                    .stat_at("package")
                    .map_err(|e| e.to_string())?
                    .info
                    .identity,
            ));
            let snapshot = Root::open(&package_path, true, None).map_err(|e| e.to_string())?;
            let inspection = inspect_pinned_package(&snapshot).map_err(|e| e.to_string())?;
            let view = inspection.registry_view(None).map_err(|e| e.to_string())?;
            container
                .root()
                .seal_execution_readonly("package")
                .map_err(|e| e.to_string())?;
            execute(&snapshot, view, options, env, executor, external)
        }
    }
}

/// Run a selected package workflow.
pub fn run(
    source: PackageSource<'_>,
    options: &RunOptions,
    env: &RunEnvironment,
    executor: &mut impl WorkflowExecutor,
) -> RunResult {
    if options.scope.as_deref() == Some("direct") {
        return RunResult {
            exit_code: 2,
            run_session_id: None,
            error: Some("explicit direct scope is not accepted".into()),
        };
    }
    run_with_resolver(source, options, env, executor, None)
}

/// Run with an optional host-authorized resolver for external dependencies.
pub fn run_with_resolver(
    source: PackageSource<'_>,
    options: &RunOptions,
    env: &RunEnvironment,
    executor: &mut impl WorkflowExecutor,
    external: Option<&dyn ExternalResolver>,
) -> RunResult {
    if options.scope.as_deref() == Some("direct") {
        return RunResult {
            exit_code: 2,
            run_session_id: None,
            error: Some("explicit direct scope is not accepted".into()),
        };
    }
    run_inner(source, options, env, executor, external).unwrap_or_else(RunResult::failure)
}

/// Run a temporary package source with the same admission rules as `run`.
pub fn temp_run(
    source: PackageSource<'_>,
    options: &RunOptions,
    env: &RunEnvironment,
    executor: &mut impl WorkflowExecutor,
) -> RunResult {
    run(source, options, env, executor)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::{fs, os::unix::fs::symlink};

    #[test]
    fn copy_error_after_partial_creation_is_cleaned_inside_the_private_capture() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let source = base.join("source");
        let destination = base.join("destination");
        fs::create_dir(&source).unwrap();
        fs::create_dir(&destination).unwrap();
        fs::write(source.join("first"), b"benign").unwrap();
        symlink("first", source.join("last")).unwrap();

        let parent = Root::open(&destination, true, None).unwrap();
        let workspace = Temporary::new(&parent, "p").unwrap();
        let source = Root::open(&source, true, None).unwrap();
        assert!(matches!(
            workspace.capture(&source),
            Err(FsafeError::Symlink)
        ));
        assert!(
            workspace
                .container()
                .root()
                .names_at("")
                .unwrap()
                .is_empty()
        );
        drop(workspace);
        assert!(parent.names_at("").unwrap().is_empty());
    }
}
