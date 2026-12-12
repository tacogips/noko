//! Register a mutable workflow through the registry's journaled mutation API.
use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::Composition,
};
use noko_cliargs::{Scanner, Token};
use noko_registry::mutable::MutableRegistry;
use std::{future::Future, path::PathBuf, pin::Pin};
use tokio_util::sync::CancellationToken;

struct Register {
    source: PathBuf,
    working_dir: Option<PathBuf>,
    output: String,
    overwrite: bool,
}
pub(super) fn parse(argv: &[String]) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let mut source = None;
    let mut working_dir = None;
    let mut output = "text".to_owned();
    let mut mutable = false;
    let mut overwrite = false;
    while let Some(token) = scanner.next_token() {
        match token {
            Token::Positional(value) if source.is_none() => source = Some(PathBuf::from(value)),
            Token::LongFlag(flag) if flag == "mutable" => mutable = true,
            Token::LongFlag(flag) if flag == "overwrite" => overwrite = true,
            Token::LongFlag(flag) if flag == "working-dir" || flag == "output" => {
                let value = scanner
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                if flag == "working-dir" {
                    working_dir = Some(value.into());
                } else if matches!(value.as_str(), "text" | "json") {
                    output = value;
                } else {
                    return Err(UsageError("invalid output format".into()));
                }
            }
            _ => return Err(UsageError("invalid workflow register arguments".into())),
        }
    }
    if !mutable {
        return Err(UsageError("workflow register requires --mutable".into()));
    }
    Ok(Box::new(Register {
        source: source.ok_or_else(|| UsageError("missing workflow path".into()))?,
        working_dir,
        output,
        overwrite,
    }))
}
impl Invocation for Register {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let cwd = self
                .working_dir
                .as_ref()
                .map_or_else(|| ctx.cwd.clone(), |dir| ctx.cwd.join(dir));
            let source = cwd.join(&self.source);
            let definition = match std::fs::read(source.join("workflow.json")) {
                Ok(bytes) => bytes,
                Err(error) => {
                    eprintln!("{error}");
                    return ExitStatus::Failure;
                }
            };
            // A derived declaration is not a complete workflow document.
            if noko_workflow::inherit::riela::is_derived(&definition) {
                eprintln!(
                    "{}",
                    noko_registry::mutable::MutableError::DerivedUnsupported
                );
                return ExitStatus::Failure;
            }
            let workflow = match noko_workflow::validate::validate_authored_bytes(&definition) {
                Ok(value) => value,
                Err(issues) => {
                    for issue in issues {
                        eprintln!("{}: {}", issue.path, issue.message);
                    }
                    return ExitStatus::Failure;
                }
            };
            let home = ctx.app_root.join("workflows");
            let registry_root = home.join("temporary-workflows");
            let temp = ctx.app_root.join("tmp");
            for path in [
                &registry_root,
                &temp,
                &ctx.app_root,
                &registry_root.join(".registry-state/locks"),
                &registry_root.join(".registry-state/transactions"),
            ] {
                if let Err(error) = noko_fsafe::ensure_private_dir(path, &Default::default()) {
                    eprintln!("{error}");
                    return ExitStatus::Failure;
                }
            }
            let registry =
                MutableRegistry::with_history_home(registry_root, temp, ctx.app_root.clone());
            let result = registry.register(workflow.id.as_str(), &source, None, &|_| true);
            if self.overwrite
                && matches!(
                    result,
                    Err(noko_registry::mutable::MutableError::RegistryConflict)
                )
            {
                return match registry.replace(workflow.id.as_str(), &source, &|_| true) {
                    Ok(()) => {
                        if self.output == "json" {
                            println!(
                                "{}",
                                serde_json::json!({"workflow_id":workflow.id.as_str()})
                            );
                        } else {
                            println!("{}", workflow.id.as_str());
                        }
                        ExitStatus::Success
                    }
                    Err(error) => {
                        eprintln!("{error}");
                        ExitStatus::Failure
                    }
                };
            }
            match result {
                Ok(result) => {
                    if self.output == "json" {
                        let mut output = serde_json::json!(result);
                        output.sort_all_objects();
                        println!("{output}");
                    } else {
                        println!("{}", result.workflow_id.as_str());
                    }
                    ExitStatus::Success
                }
                Err(error) => {
                    eprintln!("{error}");
                    ExitStatus::Failure
                }
            }
        })
    }
}
