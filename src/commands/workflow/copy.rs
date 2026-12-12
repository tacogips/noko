//! Copy a local workflow bundle into a new owned directory.
use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::{Composition, execution::resolve},
};
use noko_cliargs::{Scanner, Token};
use noko_registry::catalog::{WorkflowQuery, WorkflowScope};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;
struct CopyWorkflow {
    action: String,
    name: String,
    source: Option<String>,
    destination: Option<String>,
    scope: WorkflowScope,
    overwrite: bool,
}
pub(super) fn parse(action: &str, argv: &[String]) -> Parsed {
    let mut scan = Scanner::new(argv);
    let mut name = None;
    let mut source = None;
    let mut destination = None;
    let mut scope = WorkflowScope::Auto;
    let mut overwrite = false;
    while let Some(token) = scan.next_token() {
        match token {
            Token::Positional(v) if name.is_none() => name = Some(v),
            Token::LongFlag(f) if matches!(f.as_str(), "overwrite" | "force") => overwrite = true,
            Token::LongFlag(f) if f == "yes" => (),
            Token::ShortFlag(f) if f == "f" => overwrite = true,
            Token::LongFlag(f)
                if matches!(
                    f.as_str(),
                    "source" | "from" | "destination" | "dest" | "to" | "scope"
                ) =>
            {
                let v = scan
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                match f.as_str() {
                    "source" | "from" => source = Some(v),
                    "destination" | "dest" | "to" => destination = Some(v),
                    _ => {
                        scope = match v.as_str() {
                            "auto" => WorkflowScope::Auto,
                            "project" => WorkflowScope::Project,
                            "user" => WorkflowScope::User,
                            _ => return Err(UsageError("invalid scope".into())),
                        }
                    }
                }
            }
            _ => return Err(UsageError("invalid workflow copy arguments".into())),
        }
    }
    Ok(Box::new(CopyWorkflow {
        action: action.into(),
        name: name.ok_or_else(|| UsageError("missing workflow".into()))?,
        source,
        destination,
        scope,
        overwrite,
    }))
}
impl Invocation for CopyWorkflow {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let result = (|| -> Result<_, String> {
                if self.name.is_empty()
                    || self.name.contains('/')
                    || self.name == "."
                    || self.name == ".."
                {
                    return Err("invalid workflow name".into());
                }
                let reference = self.source.as_deref().unwrap_or(&self.name);
                let selected = resolve::resolve(
                    resolve::classify(reference, None, &ctx.cwd),
                    &ctx.cwd,
                    &ctx.app_root,
                    self.scope,
                )
                .map_err(|e| e.to_string())?;
                let query = WorkflowQuery {
                    name: selected.name,
                    scope: WorkflowScope::Auto,
                    origin_id: Some(selected.origin),
                    include_deactivated: false,
                };
                let (_, bundle) = selected
                    .catalog
                    .load_resolved(&query)
                    .map_err(|e| e.to_string())?;
                let source =
                    noko_fsafe::Root::open(&bundle.configured_workflow_directory, true, None)
                        .map_err(|e| e.to_string())?;
                let default_parent = if self.scope == WorkflowScope::User {
                    ctx.app_root.join("workflows")
                } else {
                    ctx.cwd.join(".noko/workflows")
                };
                let destination = self
                    .destination
                    .as_ref()
                    .map_or_else(|| default_parent.join(&self.name), |v| ctx.cwd.join(v));
                let parent = destination.parent().ok_or("invalid destination")?;
                let name = destination
                    .file_name()
                    .and_then(|v| v.to_str())
                    .ok_or("invalid destination")?;
                if !parent.exists() {
                    noko_fsafe::ensure_private_dir(parent, &Default::default())
                        .map_err(|e| e.to_string())?;
                }
                let parent_root =
                    noko_fsafe::Root::open(parent, true, None).map_err(|e| e.to_string())?;
                let canonical_parent = parent.canonicalize().map_err(|e| e.to_string())?;
                let source_path = bundle
                    .configured_workflow_directory
                    .canonicalize()
                    .map_err(|e| e.to_string())?;
                if source_path == canonical_parent.join(name)
                    || canonical_parent.starts_with(&source_path)
                {
                    return Err("destination overlaps source workflow".into());
                }
                if destination.exists() && !self.overwrite {
                    return Err("destination already exists; use --overwrite".into());
                }
                let mut builder = tempfile::Builder::new();
                builder.prefix(".noko-copy-");
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    builder.permissions(std::fs::Permissions::from_mode(0o700));
                }
                let staging = builder.tempdir_in(parent).map_err(|e| e.to_string())?;
                let stage_name = staging
                    .path()
                    .file_name()
                    .and_then(|v| v.to_str())
                    .ok_or("invalid staging directory")?;
                let staged_rel = format!("{stage_name}/bundle");
                source
                    .copy_tree("", &parent_root, &staged_rel)
                    .map_err(|e| e.to_string())?;
                let staged = staging.path().join("bundle");
                if self.action == "create" && bundle.workflow.id.as_str() != self.name {
                    let definition = staged.join("workflow.json");
                    let bytes = std::fs::read(&definition).map_err(|e| e.to_string())?;
                    let mut value: serde_json::Value =
                        serde_json::from_slice(&bytes).map_err(|e| e.to_string())?;
                    rename_definition(&mut value, &self.name)?;
                    value.sort_all_objects();
                    std::fs::write(
                        &definition,
                        serde_json::to_vec_pretty(&value).map_err(|e| e.to_string())?,
                    )
                    .map_err(|e| e.to_string())?;
                }
                let backup = format!("{stage_name}/previous");
                let existed = destination.exists();
                if existed {
                    parent_root.open_dir(name).map_err(|e| e.to_string())?;
                    parent_root
                        .rename_exclusive(name, &backup)
                        .map_err(|e| e.to_string())?;
                }
                if let Err(error) = parent_root.rename_exclusive(&staged_rel, name) {
                    if existed && let Err(rollback) = parent_root.rename_exclusive(&backup, name) {
                        let retained = staging.keep();
                        return Err(format!(
                            "{error}; rollback failed: {rollback}; previous bundle retained at {}",
                            retained.join("previous").display()
                        ));
                    }
                    return Err(error.to_string());
                }
                Ok(destination)
            })();
            match result {
                Ok(path) => {
                    println!("{}", path.display());
                    ExitStatus::Success
                }
                Err(e) => {
                    eprintln!("{e}");
                    ExitStatus::Failure
                }
            }
        })
    }
}

/// Give a copied definition its new id. `workflowId` is the Riela spelling and
/// a reader alias of `id`, so keeping both would leave an unreadable file.
fn rename_definition(value: &mut serde_json::Value, name: &str) -> Result<(), String> {
    let object = value
        .as_object_mut()
        .ok_or("workflow definition must be a JSON object")?;
    object.remove("workflowId");
    object.insert("id".into(), serde_json::Value::String(name.to_owned()));
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::rename_definition;

    #[test]
    fn renaming_replaces_the_riela_id_alias() {
        let mut value = serde_json::json!({"workflowId": "template", "description": "d"});
        rename_definition(&mut value, "created").unwrap();
        assert_eq!(
            value,
            serde_json::json!({"id": "created", "description": "d"})
        );
        assert!(rename_definition(&mut serde_json::json!([]), "created").is_err());
    }
}
