//! Direct workflow command argument parsing.
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::Composition,
};
use noko_cliargs::{Scanner, Token};
use noko_workflow::model::{StallRecoveryPolicy, StallStrategy};
use std::{collections::BTreeSet, future::Future, path::PathBuf, pin::Pin};
use tokio_util::sync::CancellationToken;

pub(crate) mod attachments;
mod execute;
mod host_grants;
mod remote;
mod silence;

#[derive(Default)]
struct RunArgs {
    workflow_ref: String,
    variables: Option<String>,
    variables_file: Option<PathBuf>,
    vars: Vec<String>,
    working_dir: Option<PathBuf>,
    output: Option<String>,
    attachments: Vec<String>,
    max_steps: Option<u64>,
    max_concurrency: Option<u64>,
    node_patch: Option<serde_json::Value>,
    disable_default_loop_guard: bool,
    max_loop_iterations: Option<u64>,
    default_timeout_ms: Option<u64>,
    timeout_ms: Option<u64>,
    mock_scenario: Option<String>,
    resume_session_id: Option<String>,
    instance: Option<String>,
    stall: StallRecoveryPolicy,
    scope: Option<noko_registry::catalog::WorkflowScope>,
    entry_step: Option<String>,
    instance_scope: Option<String>,
    save_instance: Option<String>,
    agent_silence_warning_ms: Option<u64>,
    agent_silence_monitor_interval_ms: Option<u64>,
    endpoint: Option<String>,
    topic: Option<String>,
    auth_token: Option<String>,
    auth_token_env: Option<String>,
    retry_failed_step: bool,
    acknowledge_interrupted: Vec<String>,
    allow_git_commit: bool,
    allow_git_push: bool,
}

pub(crate) fn parse(top: TopLevel, argv: &[String]) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let mut args = RunArgs::default();
    let mut seen = BTreeSet::new();
    while let Some(token) = scanner.next_token() {
        let (name, value) = match token {
            Token::LongFlag(name)
                if matches!(name.as_str(), "supervisor-mode" | "no-supervisor-mode") =>
            {
                return Err(UsageError(format!("unknown option --{name}")));
            }
            Token::LongFlag(name) if name == "retry-failed-step" => {
                if !seen.insert(name) {
                    return Err(UsageError("duplicate --retry-failed-step".into()));
                }
                args.retry_failed_step = true;
                continue;
            }
            Token::LongFlag(name) if name == "allow-git-commit" || name == "allow-git-push" => {
                let flag = if name == "allow-git-commit" {
                    &mut args.allow_git_commit
                } else {
                    &mut args.allow_git_push
                };
                if std::mem::replace(flag, true) {
                    return Err(UsageError(format!("duplicate --{name}")));
                }
                continue;
            }
            Token::LongFlag(name) if name == "disable-default-loop-guard" => {
                if !seen.insert(name) {
                    return Err(UsageError("duplicate --disable-default-loop-guard".into()));
                }
                args.disable_default_loop_guard = true;
                continue;
            }
            Token::Terminator => continue,
            Token::Positional(value) => {
                if !args.workflow_ref.is_empty() || value.is_empty() {
                    return Err(UsageError("expected one workflow reference".into()));
                }
                args.workflow_ref = value;
                continue;
            }
            Token::LongFlag(name) if name == "stall-recovery" || name == "no-stall-recovery" => {
                if !seen.insert("stall-recovery".to_owned()) {
                    return Err(UsageError("duplicate stall recovery option".into()));
                }
                args.stall.enabled = Some(name == "stall-recovery");
                continue;
            }
            Token::LongFlag(name) => {
                let value = scanner
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                (name, value)
            }
            Token::AttachedValue { flag, value }
                if !value.is_empty() && !value.starts_with('-') =>
            {
                (flag, value)
            }
            _ => return Err(UsageError("invalid option".into())),
        };
        if !matches!(name.as_str(), "var" | "attach" | "acknowledge-interrupted")
            && !seen.insert(name.clone())
        {
            return Err(UsageError(format!("duplicate option --{name}")));
        }
        let number = |s: &str| {
            s.parse::<u64>()
                .map_err(|_| UsageError(format!("invalid number for --{name}")))
        };
        match name.as_str() {
            "scope" => {
                args.scope = Some(match value.as_str() {
                    "project" => noko_registry::catalog::WorkflowScope::Project,
                    "user" => noko_registry::catalog::WorkflowScope::User,
                    _ => return Err(UsageError("scope must be project or user".into())),
                })
            }
            "entry-step" => args.entry_step = Some(value),
            "acknowledge-interrupted" => args.acknowledge_interrupted.push(value),
            "instance-scope" if matches!(value.as_str(), "project" | "user") => {
                args.instance_scope = Some(value)
            }
            "save-instance" => args.save_instance = Some(value),
            "agent-silence-warning-ms" => args.agent_silence_warning_ms = Some(number(&value)?),
            "agent-silence-monitor-interval-ms" => {
                args.agent_silence_monitor_interval_ms = Some(number(&value)?)
            }
            "endpoint" => args.endpoint = Some(value),
            "topic" => args.topic = Some(value),
            "auth-token" => args.auth_token = Some(value),
            "auth-token-env" => args.auth_token_env = Some(value),
            "variables" => args.variables = Some(value),
            "variables-file" => args.variables_file = Some(value.into()),
            "var" => {
                if value.split_once('=').is_none_or(|(key, _)| key.is_empty()) {
                    return Err(UsageError("--var requires k=v".into()));
                }
                args.vars.push(value);
            }
            "working-dir" => args.working_dir = Some(value.into()),
            "output" if matches!(value.as_str(), "text" | "json" | "jsonl") => {
                args.output = Some(value)
            }
            "attach" => {
                let (path, role) = value
                    .rsplit_once(':')
                    .map_or((value.as_str(), None), |(path, role)| (path, Some(role)));
                if path.is_empty() || role.is_some_and(str::is_empty) {
                    return Err(UsageError("--attach requires NODE=PATH[:ROLE]".into()));
                }
                args.attachments.push(value);
            }
            "max-steps" => args.max_steps = Some(number(&value)?),
            "max-concurrency" => args.max_concurrency = Some(number(&value)?),
            "node-patch" => {
                let patch: serde_json::Value = serde_json::from_str(&value)
                    .map_err(|_| UsageError("--node-patch requires a JSON object".into()))?;
                if !patch.is_object() {
                    return Err(UsageError("--node-patch requires a JSON object".into()));
                }
                args.node_patch = Some(patch);
            }
            "max-loop-iterations" => args.max_loop_iterations = Some(number(&value)?),
            "default-timeout-ms" => args.default_timeout_ms = Some(number(&value)?),
            "timeout-ms" => args.timeout_ms = Some(number(&value)?),
            "mock-scenario" => args.mock_scenario = Some(value),
            "resume-session-id" => args.resume_session_id = Some(value),
            "instance" => args.instance = Some(value),
            "stall-check-interval-seconds" => {
                args.stall.check_interval_seconds = Some(number(&value)?)
            }
            "stall-threshold-seconds" => args.stall.stall_threshold_seconds = Some(number(&value)?),
            "stall-nudge-grace-seconds" => args.stall.nudge_grace_seconds = Some(number(&value)?),
            "stall-max-nudges" => {
                args.stall.max_nudges = Some(
                    u32::try_from(number(&value)?)
                        .map_err(|_| UsageError("max nudges out of range".into()))?,
                )
            }
            "stall-max-handover-restarts" => {
                args.stall.max_handover_restarts = Some(
                    u32::try_from(number(&value)?)
                        .map_err(|_| UsageError("max handover restarts out of range".into()))?,
                )
            }
            "stall-nudge-prompt" => args.stall.nudge_prompt = Some(value),
            "stall-strategy" => {
                args.stall.strategy = Some(match value.as_str() {
                    "nudge" => StallStrategy::Nudge,
                    "rerun" => StallStrategy::Rerun,
                    _ => return Err(UsageError("invalid stall strategy".into())),
                })
            }
            _ => return Err(UsageError(format!("unknown or invalid option --{name}"))),
        }
    }
    if args.workflow_ref.is_empty() {
        return Err(UsageError("missing workflow reference".into()));
    }
    if args.topic.is_some() && (args.endpoint.is_none() || args.resume_session_id.is_some()) {
        return Err(UsageError(
            "--topic requires a fresh serve launch via --endpoint".into(),
        ));
    }
    if !args.attachments.is_empty() && (args.endpoint.is_some() || args.resume_session_id.is_some())
    {
        return Err(UsageError(
            "--attach is supported only for fresh local runs".into(),
        ));
    }
    if args.endpoint.is_none()
        && args.instance_scope.is_some()
        && args.instance.is_none()
        && args.save_instance.is_none()
    {
        return Err(UsageError(
            "--instance-scope requires --instance or --save-instance".into(),
        ));
    }
    if args.retry_failed_step && args.resume_session_id.is_none() && args.endpoint.is_none() {
        return Err(UsageError(
            "--retry-failed-step requires --resume-session-id".into(),
        ));
    }
    if !args.acknowledge_interrupted.is_empty() && args.resume_session_id.is_none() {
        return Err(UsageError(
            "--acknowledge-interrupted requires --resume-session-id".into(),
        ));
    }
    if !args.acknowledge_interrupted.is_empty()
        && (args.retry_failed_step || args.max_steps.is_some())
    {
        return Err(UsageError(
            "--acknowledge-interrupted cannot be combined with --retry-failed-step or --max-steps"
                .into(),
        ));
    }
    if args.resume_session_id.is_some()
        && (args.variables.is_some()
            || args.variables_file.is_some()
            || !args.vars.is_empty()
            || args.instance.is_some())
    {
        return Err(UsageError(
            "--resume-session-id cannot be combined with --variables, --variables-file, --var, or --instance".into(),
        ));
    }
    if top == TopLevel::Loop && args.endpoint.is_some() {
        return Err(UsageError(
            "--endpoint is unavailable for loop start".into(),
        ));
    }
    if args.entry_step.is_some() && args.resume_session_id.is_some() {
        return Err(UsageError(
            "--entry-step conflicts with --resume-session-id".into(),
        ));
    }
    if args.save_instance.is_some() && args.resume_session_id.is_some() {
        return Err(UsageError(
            "--save-instance conflicts with --resume-session-id".into(),
        ));
    }
    if args.disable_default_loop_guard
        && (args.max_steps.is_some() || args.max_loop_iterations.is_some())
    {
        return Err(UsageError(
            "--disable-default-loop-guard conflicts with --max-steps and --max-loop-iterations"
                .into(),
        ));
    }
    if args.allow_git_push && !args.allow_git_commit {
        return Err(UsageError(
            "--allow-git-push requires --allow-git-commit".into(),
        ));
    }
    if args.allow_git_commit && args.endpoint.is_some() {
        return Err(UsageError(
            "--allow-git-commit is supported only for local runs".into(),
        ));
    }
    let warning = args.agent_silence_warning_ms.unwrap_or(120_000);
    let interval = args.agent_silence_monitor_interval_ms.unwrap_or(1_000);
    if !(1..=86_400_000).contains(&warning)
        || !(100..=60_000).contains(&interval)
        || interval > warning
    {
        return Err(UsageError(
            "invalid --agent-silence-warning-ms or --agent-silence-monitor-interval-ms".into(),
        ));
    }
    noko_workflow::model::validate_stall_policy_fields(&args.stall)
        .map_err(|e| UsageError(e.to_string()))?;
    Ok(Box::new(args))
}

pub(crate) fn help(_top: TopLevel) -> &'static str {
    "Usage: noko run <workflow> [options]\nOptions: --variables JSON|@FILE --variables-file FILE --var KEY=VALUE\n  --scope project|user --working-dir DIR\n  --output text|json|jsonl\n  --attach NODE=PATH[:ROLE]\n  --max-steps N --max-loop-iterations N --default-timeout-ms N --timeout-ms N\n  --mock-scenario FILE --resume-session-id ID --instance NAME\n  --stall-recovery --no-stall-recovery --stall-check-interval-seconds N\n  --stall-threshold-seconds N --stall-nudge-grace-seconds N --stall-strategy nudge|rerun\n  --stall-nudge-prompt TEXT --stall-max-nudges N --stall-max-handover-restarts N\n  --node-patch JSON --max-concurrency N --disable-default-loop-guard\n  --instance-scope project|user --save-instance NAME --agent-silence-warning-ms N\n  --agent-silence-monitor-interval-ms N --entry-step ID\n  --endpoint URL --topic TOPIC --auth-token TOKEN --auth-token-env VAR\n  --allow-git-commit --allow-git-push (local runs; off by default)\n\nEnabled autonomous pools are validated then rejected with AUTONOMY_NOT_AVAILABLE.\n--topic launches are rejected with TOPIC_POOL_NOT_ENABLED in this release."
}

impl Invocation for RunArgs {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(execute::run(*self, ctx, cancel))
    }
}

#[cfg(test)]
mod acknowledge_flag_tests {
    use super::*;

    fn refused(extra: &[&str]) -> String {
        let mut argv: Vec<String> = [
            "wf",
            "--resume-session-id",
            "s1",
            "--acknowledge-interrupted",
            "e1",
        ]
        .into_iter()
        .map(String::from)
        .collect();
        argv.extend(extra.iter().map(|v| (*v).to_owned()));
        match parse(TopLevel::Run, &argv) {
            Err(UsageError(message)) => message,
            Ok(_) => panic!("the combination must be a usage error"),
        }
    }

    #[test]
    fn acknowledging_cannot_be_combined_with_retry_or_a_step_budget() {
        for extra in [&["--retry-failed-step"][..], &["--max-steps", "5"][..]] {
            let message = refused(extra);
            assert!(
                message.contains("--acknowledge-interrupted cannot be combined"),
                "{message}"
            );
        }
    }

    #[test]
    fn removed_runtime_path_and_registry_flags_return_usage_error() {
        for argv in [
            vec!["demo", "--session-store", "/tmp/s"],
            vec!["demo", "--artifact-root", "/tmp/a"],
            vec!["demo", "--workflow-definition-dir", "/tmp/w"],
            vec!["demo", "--runtime-environment-file", "/tmp/e"],
            vec!["demo", "--from-registry"],
        ] {
            let argv: Vec<String> = argv.into_iter().map(String::from).collect();
            assert!(
                matches!(parse(TopLevel::Run, &argv), Err(UsageError(_))),
                "expected UsageError for {argv:?}"
            );
        }
        let loop_argv: Vec<String> = ["x", "--from-registry"]
            .into_iter()
            .map(String::from)
            .collect();
        assert!(matches!(
            parse(TopLevel::Loop, &loop_argv),
            Err(UsageError(_))
        ));
    }
}
