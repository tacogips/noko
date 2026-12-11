use super::*;
use crate::composition::parents::InstalledParentResolver;
use noko_pkg::runner::{
    self, PackageSource, RunEnvironment, RunOptions, WorkflowExecutor, WorkflowRunOutcome,
};
use noko_registry::bundle::resolved::ResolvedBundle;

struct RuntimeExecutor<'a> {
    ctx: &'a Composition,
    command: &'a Command,
    cancel: CancellationToken,
}
impl WorkflowExecutor for RuntimeExecutor<'_> {
    fn run_package_workflow(
        &mut self,
        bundle: &ResolvedBundle,
        _options: &RunOptions,
        _environment: &RunEnvironment,
    ) -> Result<WorkflowRunOutcome, String> {
        let base = &bundle.configured_workflow_directory;
        let resolved = if let Some(relative) = self.command.option("workflow-definition-dir") {
            let path = Path::new(relative);
            if path.is_absolute()
                || path
                    .components()
                    .any(|c| matches!(c, std::path::Component::ParentDir))
            {
                return Err(super::support::DEFINITION_DIR_ERROR.into());
            }
            let base = base.canonicalize().map_err(|e| e.to_string())?;
            let result = base.join(path).canonicalize().map_err(|e| e.to_string())?;
            if !result.starts_with(&base) {
                return Err("workflow definition directory escapes package".into());
            }
            result
        } else {
            base.to_path_buf()
        };
        let path = resolved.to_str().ok_or("invalid workflow directory")?;
        let mut args = vec![path.to_owned()];
        for (name, value) in &self.command.options {
            if name == "scope" {
                continue;
            }
            if name == "workflow-definition-dir" {
                continue;
            }
            args.push(format!("--{name}"));
            if let Some(value) = value {
                args.push(value.clone());
            }
        }
        let cwd = self.ctx.cwd.canonicalize().map_err(|e| e.to_string())?;
        let home = self.ctx.home.canonicalize().map_err(|e| e.to_string())?;
        let app_root = self
            .ctx
            .app_root
            .strip_prefix(&self.ctx.home)
            .map(|relative| home.join(relative))
            .unwrap_or_else(|_| self.ctx.app_root.clone());
        let runtime_context = Composition {
            parity_overrides: self.ctx.parity_overrides.clone(),
            env: self.ctx.env.clone(),
            home,
            cwd,
            app_root,
            executable: self.ctx.executable.clone(),
        };
        let invocation = crate::commands::run::parse(crate::cli::toplevel::TopLevel::Run, &args)
            .map_err(|e| e.to_string())?;
        let status = std::thread::scope(|scope| {
            scope
                .spawn(|| {
                    let runtime = tokio::runtime::Builder::new_current_thread()
                        .enable_all()
                        .build()
                        .map_err(|e| e.to_string())?;
                    Ok::<_, String>(
                        runtime.block_on(invocation.execute(&runtime_context, self.cancel.clone())),
                    )
                })
                .join()
                .map_err(|_| "workflow runtime thread panicked".to_owned())?
        })
        .map_err(|e| e.to_string())?;
        Ok(WorkflowRunOutcome {
            session_id: None,
            exit_code: Some(status.code()),
        })
    }
}
impl Command {
    pub(super) fn run_package(
        &self,
        ctx: &Composition,
        cwd: &Path,
        cancel: &CancellationToken,
    ) -> Result<ExitStatus, String> {
        let name = self.one()?;
        let path = typed_path(cwd, name)?;
        let target = scope(ctx, cwd, self.option("scope"))?;
        let reader = noko_pkg::installed::InstalledReader::new(
            target.root.join("packages"),
            target.lock_root,
        );
        let source = if path.is_dir() {
            PackageSource::Directory(&path)
        } else if path.is_file() {
            PackageSource::Archive(&path)
        } else {
            PackageSource::Installed {
                name,
                reader: &reader,
                scope: if self.option("scope") == Some("user") {
                    noko_registry::catalog::CatalogScope::User
                } else {
                    noko_registry::catalog::CatalogScope::Project
                },
            }
        };
        let options = RunOptions {
            scope: self.option("scope").map(str::to_owned),
            ..Default::default()
        };
        let environment = RunEnvironment {
            working_directory: cwd.to_path_buf(),
        };
        let mut executor = RuntimeExecutor {
            ctx,
            command: self,
            cancel: cancel.clone(),
        };
        // A derived workflow's parent may live in another installed user package.
        // The resolver keeps that parent's snapshot until the run has finished.
        let parents = InstalledParentResolver::new(&ctx.app_root, cwd);
        let result = runner::run_with_resolver(
            source,
            &options,
            &environment,
            &mut executor,
            Some(&parents),
        );
        if let Some(error) = result.error {
            eprintln!("package: {error}");
        }
        Ok(ExitStatus::child(result.exit_code))
    }
}
