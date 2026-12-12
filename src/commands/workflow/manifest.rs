//! Validate workflow package manifests.
#![forbid(unsafe_code)]

use std::{future::Future, pin::Pin};

use noko_cliargs::{Scanner, Token};
use tokio_util::sync::CancellationToken;

use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::Composition,
};

use super::db_helpers::check_removed_flag;

struct Validate {
    path: String,
    dir: Option<String>,
    output: String,
    executable: bool,
}

pub(super) fn parse(argv: &[String]) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let mut path = None;
    let mut dir = None;
    let mut output = String::from("text");
    let mut executable = false;
    while let Some(token) = scanner.next_token() {
        match token {
            Token::Positional(v) if path.is_none() => path = Some(v),
            Token::LongFlag(flag) => {
                check_removed_flag(&flag)?;
                if flag == "executable" {
                    executable = true;
                    continue;
                }
                if flag == "working-dir" || flag == "output" {
                    let value = scanner
                        .consume_value(true)
                        .map_err(|e| UsageError(e.to_string()))?;
                    if flag == "working-dir" {
                        dir = Some(value);
                    } else if matches!(value.as_str(), "json" | "text") {
                        output = value;
                    } else {
                        return Err(UsageError("invalid output format".into()));
                    }
                    continue;
                }
                return Err(UsageError(format!("unsupported option --{flag}")));
            }
            _ => return Err(UsageError("invalid manifest arguments".into())),
        }
    }
    Ok(Box::new(Validate {
        path: path.ok_or_else(|| UsageError("missing manifest path".into()))?,
        dir,
        output,
        executable,
    }))
}

impl Invocation for Validate {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let dir = self
                .dir
                .as_deref()
                .map_or_else(|| ctx.cwd.clone(), |p| ctx.cwd.join(p));
            let path = dir.join(&self.path);
            let source = if path
                .file_name()
                .is_some_and(|name| name == "riela-package.json")
            {
                noko_pkg::manifest::ManifestSource::Riela
            } else {
                noko_pkg::manifest::ManifestSource::Noko
            };
            let result = std::fs::read(&path)
                .map_err(|e| e.to_string())
                .and_then(|b| {
                    noko_pkg::manifest::WorkflowManifest::decode(&b, source)
                        .map_err(|e| e.to_string())
                });
            match result {
                Ok(manifest) => {
                    if self.executable
                        && let Err(error) = manifest.require_execution_supported()
                    {
                        eprintln!("{error}");
                        return ExitStatus::Failure;
                    }
                    if self.output == "json" {
                        println!("{{\"valid\":true}}");
                    } else {
                        println!("manifest is valid");
                    }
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
