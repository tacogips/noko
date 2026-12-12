//! Execute a selected workflow step.
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::Composition,
};
use noko_cliargs::{Scanner, Token};
use std::{collections::BTreeMap, future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

struct CallStep {
    workflow: String,
    step: String,
    options: BTreeMap<String, String>,
}
pub(crate) fn parse(_: TopLevel, argv: &[String]) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let mut positional = Vec::new();
    let mut options = BTreeMap::new();
    while let Some(token) = scanner.next_token() {
        match token {
            Token::Positional(value) => positional.push(value),
            Token::LongFlag(name) => {
                if name == "supervisor-mode" {
                    return Err(UsageError(
                        "--supervisor-mode is unavailable until P7-16e-B".into(),
                    ));
                }
                let value = scanner
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                super::exec::insert_option(&mut options, name, value)?;
            }
            Token::AttachedValue { flag, value } if !value.is_empty() => {
                super::exec::insert_option(&mut options, flag, value)?
            }
            _ => return Err(UsageError("invalid call-step arguments".into())),
        }
    }
    if positional.len() != 2 {
        return Err(UsageError("expected workflow and step ID".into()));
    }
    super::exec::validate_options(&options)?;
    Ok(Box::new(CallStep {
        workflow: positional.remove(0),
        step: positional.remove(0),
        options,
    }))
}
pub(crate) fn help(_: TopLevel) -> &'static str {
    "Usage: noko call-step <workflow> <step-id> [options]\nOptions: --variables JSON|@FILE --message-json JSON --message-file FILE --timeout-ms N --max-steps N --mock-scenario FILE --resume-step-exec ID --continue-session ID --prompt-variant NAME"
}
impl Invocation for CallStep {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            match super::exec::run_step(ctx, &self.workflow, &self.step, &self.options, cancel)
                .await
            {
                Ok(()) => ExitStatus::Success,
                Err(error) => {
                    eprintln!("{error}");
                    if error.starts_with("INVALID_EXECUTION:") {
                        ExitStatus::Usage
                    } else {
                        ExitStatus::Failure
                    }
                }
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn call_step_rejects_removed_path_flags() {
        for argv in [
            vec!["wf", "step", "--workflow-definition-dir", "/tmp/w"],
            vec!["wf", "step", "--session-store", "/tmp/s"],
            vec!["wf", "step", "--artifact-root", "/tmp/a"],
        ] {
            let argv: Vec<String> = argv.into_iter().map(String::from).collect();
            assert!(
                matches!(parse(TopLevel::CallStep, &argv), Err(UsageError(_))),
                "expected UsageError for {argv:?}"
            );
        }
    }
}
