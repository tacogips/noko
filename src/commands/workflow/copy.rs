//! Export/copy a DB workflow into a new owned directory (`noko workflow checkout|create`, D39).
#![forbid(unsafe_code)]

use std::{future::Future, pin::Pin};

use noko_cliargs::{Scanner, Token};
use noko_store_sqlite::workflows::PackageScope;
use tokio_util::sync::CancellationToken;

use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::{Composition, session_store::LocalSessionStore},
};

use super::{
    db_helpers::{
        check_removed_flag, load_visible_db_snapshot, parse_package_scope, resolve_input_path,
    },
    export::export_snapshot_to_dir,
};

struct CopyWorkflow {
    action: String,
    name: String,
    source: Option<String>,
    destination: Option<String>,
    scope: Option<PackageScope>,
    overwrite: bool,
}

pub(super) fn parse(action: &str, argv: &[String]) -> Parsed {
    let mut scan = Scanner::new(argv);
    let mut name = None;
    let mut source = None;
    let mut destination = None;
    let mut scope = None;
    let mut overwrite = false;

    while let Some(token) = scan.next_token() {
        match token {
            Token::Positional(v) if name.is_none() => name = Some(v),
            Token::ShortFlag(f) if f == "f" => overwrite = true,
            Token::LongFlag(flag) => {
                check_removed_flag(&flag)?;
                match flag.as_str() {
                    "overwrite" | "force" => {
                        overwrite = true;
                        continue;
                    }
                    "yes" => continue,
                    _ => {}
                }
                let v = scan
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                match flag.as_str() {
                    "source" | "from" => source = Some(v),
                    "destination" | "dest" | "to" => destination = Some(v),
                    "scope" => scope = parse_package_scope(&v)?,
                    _ => return Err(UsageError(format!("unsupported option --{flag}"))),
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
                let store = LocalSessionStore::open_configured(ctx).map_err(|e| e.to_string())?;
                let reference = self.source.as_deref().unwrap_or(&self.name);
                let snapshot = load_visible_db_snapshot(ctx, &store, reference, self.scope, false)?;

                let destination = self.destination.as_ref().map_or_else(
                    || ctx.cwd.join(&self.name),
                    |v| resolve_input_path(&ctx.cwd, std::path::Path::new(v)),
                );
                if destination.exists() && !self.overwrite {
                    return Err("destination already exists; use --overwrite".into());
                }
                let parent = destination.parent().ok_or("invalid destination")?;
                let leaf = destination
                    .file_name()
                    .and_then(|v| v.to_str())
                    .ok_or("invalid destination")?;
                if !parent.exists() {
                    noko_fsafe::ensure_private_dir(parent, &Default::default())
                        .map_err(|e| e.to_string())?;
                }
                let parent_root =
                    noko_fsafe::Root::open(parent, true, None).map_err(|e| e.to_string())?;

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
                let staged = staging.path().join("bundle");
                let rename_id = (self.action == "create" && snapshot.record.id != self.name)
                    .then_some(self.name.as_str());
                export_snapshot_to_dir(&snapshot, &staged, false, rename_id)?;

                let staged_rel = format!("{stage_name}/bundle");
                let backup = format!("{stage_name}/previous");
                let existed = destination.exists();
                if existed {
                    parent_root.open_dir(leaf).map_err(|e| e.to_string())?;
                    parent_root
                        .rename_exclusive(leaf, &backup)
                        .map_err(|e| e.to_string())?;
                }
                if let Err(error) = parent_root.rename_exclusive(&staged_rel, leaf) {
                    if existed && let Err(rollback) = parent_root.rename_exclusive(&backup, leaf) {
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
