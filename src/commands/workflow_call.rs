//! Call another workflow.
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::Composition,
};
use noko_cliargs::{Scanner, Token};
use std::{collections::BTreeMap, future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

struct WorkflowCall {
    caller: String,
    target: String,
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
            _ => return Err(UsageError("invalid workflow-call arguments".into())),
        }
    }
    if positional.len() != 2 {
        return Err(UsageError("expected caller and target workflows".into()));
    }
    super::exec::validate_options(&options)?;
    Ok(Box::new(WorkflowCall {
        caller: positional.remove(0),
        target: positional.remove(0),
        options,
    }))
}
pub(crate) fn help(_: TopLevel) -> &'static str {
    "Usage: noko workflow-call <caller-workflow> <target-workflow> [options]\nOptions: --variables JSON|@FILE --message-json JSON --message-file FILE --timeout-ms N --max-steps N --mock-scenario FILE --resume-step-exec ID --continue-session ID --prompt-variant NAME"
}
impl Invocation for WorkflowCall {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            use crate::composition::{
                execution::{provider::ResolvedCaller, resolve},
                session_store::{LocalSessionStore, SessionStoreError},
            };
            let store = match LocalSessionStore::open_configured(ctx) {
                Ok(store) => store,
                Err(error) => {
                    eprintln!("{error}");
                    return if matches!(error, SessionStoreError::Config(_)) {
                        ExitStatus::Usage
                    } else {
                        ExitStatus::Failure
                    };
                }
            };
            let caller = match resolve::resolve_db_workflow(ctx, &store, &self.caller, None, false)
            {
                Ok(snapshot) => {
                    let id = match noko_workflow::model::WorkflowId::new(&snapshot.record.id) {
                        Ok(id) => id,
                        Err(error) => {
                            eprintln!("{error}");
                            return ExitStatus::Failure;
                        }
                    };
                    ResolvedCaller {
                        name: snapshot.record.id,
                        id,
                    }
                }
                Err(error) => {
                    eprintln!("{error}");
                    return ExitStatus::Failure;
                }
            };
            match super::exec::run_workflow(ctx, caller, &self.target, &self.options, cancel).await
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
