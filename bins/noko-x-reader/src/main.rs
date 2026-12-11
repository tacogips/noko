#![forbid(unsafe_code)]

use std::future::Future;

use noko_plugin_x_cli::{
    Outcome, Tier, error, reader_collect, reader_digest, reader_graphql_query, reader_sdk_query,
};
use noko_plugin_x_core::{
    env::{EnvMap, Secret},
    error::XErrorCode,
    memory::UserMemory,
};
use noko_plugin_x_read::{
    graphql_read::Projection,
    recent_search::execute::{
        ApiOrigin, ProviderProblem, ReadExecutor, ReadOutcome, ReadPage, ReadReport,
        RecentSearchError, ResourceUsage, RetryDiagnostics,
    },
    sdk_reader::ReadPlan,
};
use serde_json::json;
use tokio_util::sync::CancellationToken;

mod collect;
mod digest;
mod read_runtime;
mod sdk_query;
mod stream;

fn stream_help(args: &[String]) -> Option<&'static str> {
    matches!(
        noko_plugin_x_cli::reader_stream(args),
        Ok(Some(noko_plugin_x_cli::ReaderStream::Help))
    )
    .then_some(noko_plugin_x_cli::STREAM_HELP)
}

fn explicit_help(args: &[String]) -> Option<&'static str> {
    if matches!(args, [flag] if flag == "--help" || flag == "-h") {
        Some(noko_plugin_x_cli::READER_HELP)
    } else {
        stream_help(args)
    }
}

fn generic_help(args: &[String]) -> bool {
    if args
        .last()
        .is_some_and(|arg| matches!(arg.as_str(), "-h" | "--help"))
    {
        return true;
    }
    if args.last().is_none_or(|arg| arg != "help") {
        return false;
    }
    let command: Vec<&str> = args[..args.len() - 1].iter().map(String::as_str).collect();
    matches!(
        command.as_slice(),
        [] | ["graphql", "query"]
            | ["sdk-query"]
            | ["collect"]
            | ["digest"]
            | ["stream", "sample"]
            | ["stream", "filtered"]
            | ["capabilities", "list"]
            | ["health"]
            | ["version"]
    )
}

#[cfg(test)]
mod help_regression_tests {
    use super::*;
    #[test]
    fn stream_help_takes_precedence_and_trailing_help_is_not_a_flag() {
        for flag in ["--help", "-h"] {
            assert_eq!(
                explicit_help(&[flag.to_owned()]),
                Some(noko_plugin_x_cli::READER_HELP)
            );
            let args = vec!["stream".to_owned(), flag.to_owned()];
            assert_eq!(explicit_help(&args), Some(noko_plugin_x_cli::STREAM_HELP));
        }
        assert!(generic_help(&["help".to_owned()]));
        let args = vec![
            "graphql".to_owned(),
            "query".to_owned(),
            "--document".to_owned(),
            "help".to_owned(),
        ];
        assert!(!generic_help(&args));
    }
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if let Some(help) = explicit_help(&args) {
        println!("{help}");
        return;
    }
    if generic_help(&args) {
        if args.len() > 1 {
            let command = args[..args.len() - 1]
                .iter()
                .take_while(|arg| !arg.starts_with('-'))
                .cloned()
                .collect::<Vec<_>>()
                .join(" ");
            if !command.is_empty() {
                println!("Usage: {} {command} [OPTIONS]", env!("CARGO_PKG_NAME"));
                return;
            }
        }
        println!(
            "Usage: noko-x-reader <COMMAND> [OPTIONS]\n\nCommands: graphql query, sdk-query, collect, digest, stream sample, stream filtered, capabilities list, health, version"
        );
        return;
    }
    match noko_plugin_x_cli::reader_stream(&args) {
        Ok(Some(noko_plugin_x_cli::ReaderStream::Help)) => {
            println!("{}", noko_plugin_x_cli::STREAM_HELP);
            return;
        }
        Ok(Some(command)) => match stream::run(command).await {
            Ok(()) => return,
            Err(outcome) => {
                eprintln!("{}", output_text(outcome.output, false));
                std::process::exit(outcome.code);
            }
        },
        Err(outcome) => {
            eprintln!("{}", output_text(outcome.output, false));
            std::process::exit(outcome.code);
        }
        Ok(None) => {}
    }
    let (result, pretty) = dispatch_command(&args).await;
    let serialized = output_text(result.output, pretty && result.code == 0);
    let token = bearer_token();
    let output = match scrub_output(&serialized, token.as_ref().map(Secret::expose)) {
        Ok(output) => output,
        Err(_) => {
            eprintln!("response redaction failed");
            std::process::exit(2);
        }
    };
    if result.code == 0 {
        println!("{output}");
    } else {
        eprintln!("{output}");
    }
    std::process::exit(result.code);
}

/// JSON output with sorted keys.
fn output_text(mut value: serde_json::Value, pretty: bool) -> String {
    value.sort_all_objects();
    if pretty {
        format!("{value:#}")
    } else {
        value.to_string()
    }
}

fn scrub_output(
    output: &str,
    token: Option<&str>,
) -> Result<String, noko_redact::RedactionFailure> {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    if let Some(token) = token {
        redactor.register_exact_secret(token);
    }
    redactor.scrub_json_response(output)
}

async fn dispatch_command(args: &[String]) -> (Outcome, bool) {
    match reader_digest(args) {
        Ok(Some(command)) => return (digest::run(std::io::stdin().lock()), command.pretty),
        Ok(None) => {}
        Err(outcome) => return (outcome, false),
    }
    match reader_collect(args) {
        Ok(Some(command)) => (
            collect::run(
                std::io::stdin().lock(),
                command.timeout,
                bearer_token,
                read_runtime::host_state_dir,
            )
            .await,
            command.pretty,
        ),
        Ok(None) => sdk_or_graphql(args).await,
        Err(outcome) => (outcome, false),
    }
}

async fn sdk_or_graphql(args: &[String]) -> (Outcome, bool) {
    match reader_sdk_query(args) {
        Ok(Some(command)) => (
            sdk_query::dispatch(
                std::io::stdin().lock(),
                command.timeout,
                bearer_token,
                read_runtime::host_state_dir,
                sdk_query::execute,
                read_runtime::persist_usage,
            )
            .await,
            command.pretty,
        ),
        Err(outcome) => (outcome, false),
        Ok(None) => {
            dispatch(
                args,
                bearer_token,
                runtime_user_memory,
                |plan, token, memory| async move {
                    let executor = ReadExecutor::new(ApiOrigin::X);
                    let cancel = CancellationToken::new();
                    match memory {
                        Some(mut memory) => {
                            executor
                                .execute_read_bearer_with_user_memory(
                                    &plan,
                                    &token,
                                    &cancel,
                                    &mut memory,
                                )
                                .await
                        }
                        None => {
                            executor
                                .execute_read_bearer_with_diagnostics(&plan, &token, &cancel)
                                .await
                        }
                    }
                },
            )
            .await
        }
    }
}

fn bearer_token() -> Option<Secret> {
    std::env::var("X_BEARER_TOKEN")
        .ok()
        .filter(|token| !token.trim().is_empty())
        .map(Secret::new)
}

fn runtime_user_memory() -> Result<Option<UserMemory>, XErrorCode> {
    read_user_memory(|key| match std::env::var(key) {
        Ok(value) => Ok(Some(value)),
        Err(std::env::VarError::NotPresent) => Ok(None),
        Err(std::env::VarError::NotUnicode(_)) => Err(XErrorCode::ValidationError),
    })
}

fn read_user_memory(
    mut read: impl FnMut(&str) -> Result<Option<String>, XErrorCode>,
) -> Result<Option<UserMemory>, XErrorCode> {
    const JSON_KEY: &str = "X_GW_USER_MEMORY_JSON";
    const PARTS_KEY: &str = "X_GW_USER_MEMORY_PARTS";

    let mut env = EnvMap::new();
    if let Some(parts) = read(PARTS_KEY)? {
        // Read only the slots the core codec will consume.
        let count = parts
            .parse::<usize>()
            .ok()
            .filter(|count| (1..=100).contains(count))
            .unwrap_or(0);
        env.insert(PARTS_KEY.to_owned(), parts);
        for index in 0..count {
            let key = format!("{JSON_KEY}_{index}");
            if let Some(part) = read(&key)? {
                env.insert(key, part);
            }
        }
    } else if let Some(value) = read(JSON_KEY)? {
        env.insert(JSON_KEY.to_owned(), value);
    }
    UserMemory::from_env(&env).map_err(|_| XErrorCode::ValidationError)
}

async fn dispatch<F, T>(
    args: &[String],
    credential: impl FnOnce() -> Option<Secret>,
    user_memory: impl FnOnce() -> Result<Option<UserMemory>, XErrorCode>,
    execute: impl FnOnce(ReadPlan, Secret, Option<UserMemory>) -> F,
) -> (Outcome, bool)
where
    F: Future<Output = T>,
    T: Into<ReadReport>,
{
    let command = match reader_graphql_query(args) {
        Ok(Some(command)) => command,
        Ok(None) => return (noko_plugin_x_cli::run(Tier::Reader, args), false),
        Err(outcome) => return (outcome, false),
    };
    let outcome = async {
        let (plan, projection) = Projection::plan(command.document, command.timeout)?;
        let token = match validated_bearer(credential) {
            Ok(token) => token,
            Err(outcome) => return Ok(outcome),
        };
        let memory = if !read_runtime::supports_user_cache(&plan) {
            None
        } else {
            match user_memory() {
                Ok(memory) => memory,
                Err(category) => return Ok(not_started_error(category)),
            }
        };
        let memory_enabled = memory.is_some();
        let ReadReport {
            result,
            failure,
            resource_usage,
            user_memory,
        } = execute(plan, token, memory).await.into();
        let resource_usage = resource_usage.as_ref();
        let page = match read_page(result, failure, resource_usage) {
            Ok(page) => page,
            Err(outcome) => return Ok(outcome),
        };
        let mut output = match projection.project(page) {
            Ok(output) => output,
            Err(category) => return Ok(request_error(category, None, None, resource_usage)),
        };
        if let Some(usage) = resource_usage {
            output["extensions"]["resourceUsage"] = json!(usage);
        }
        if memory_enabled {
            let (delta, unavailable_count) = user_memory
                .map(|report| (report.delta, report.unavailable_count))
                .unwrap_or_default();
            output["extensions"]["userMemory"] = json!(delta);
            output["extensions"]["userMemoryUnavailableCount"] = json!(unavailable_count);
        }
        let output = if command.json {
            json!({"ok": true, "data": output})
        } else {
            output
        };
        Ok(Outcome { code: 0, output })
    }
    .await
    .unwrap_or_else(error);
    (outcome, command.pretty)
}

fn validated_bearer(credential: impl FnOnce() -> Option<Secret>) -> Result<Secret, Outcome> {
    let token = credential().ok_or_else(|| not_started_error(XErrorCode::AuthMissing))?;
    let value = token.expose();
    if value.is_empty() || !value.bytes().all(|byte| byte.is_ascii_graphic()) {
        return Err(not_started_error(XErrorCode::AuthInvalid));
    }
    Ok(token)
}

fn read_page(
    result: Result<ReadOutcome, RecentSearchError>,
    failure: Option<RetryDiagnostics>,
    resource_usage: Option<&ResourceUsage>,
) -> Result<ReadPage, Outcome> {
    match result {
        Ok(ReadOutcome::Page(page)) => Ok(page),
        Ok(ReadOutcome::ProviderFailure(status))
        | Err(RecentSearchError::ProviderStatus(status)) => Err(request_error(
            provider_status(status.as_u16()),
            failure,
            None,
            resource_usage,
        )),
        Ok(ReadOutcome::ProviderFailureWithProblem(status, problem))
        | Err(RecentSearchError::ProviderStatusWithProblem(status, problem)) => Err(request_error(
            provider_status(status.as_u16()),
            failure,
            Some(problem),
            resource_usage,
        )),
        Err(error) => {
            let category = match error {
                RecentSearchError::InvalidAuthorization => XErrorCode::AuthInvalid,
                RecentSearchError::TimedOut
                | RecentSearchError::Transport
                | RecentSearchError::Cancelled => XErrorCode::NetworkFailure,
                RecentSearchError::InvalidRequest => XErrorCode::InternalError,
                _ => XErrorCode::UpstreamFailure,
            };
            Err(request_error(category, failure, None, resource_usage))
        }
    }
}

fn not_started_error(category: XErrorCode) -> Outcome {
    request_error(category, Some(RetryDiagnostics::not_started()), None, None)
}

fn request_error(
    category: XErrorCode,
    diagnostics: Option<RetryDiagnostics>,
    problem: Option<ProviderProblem>,
    resource_usage: Option<&ResourceUsage>,
) -> Outcome {
    let mut outcome = error(category);
    let fields = &mut outcome.output["error"];
    if let Some(problem) = problem {
        fields["providerProblem"] = json!(problem.as_str());
    }
    if let Some(diagnostics) = diagnostics {
        fields["requestAttempts"] = json!(diagnostics.request_attempts);
        fields["retryAttempts"] = json!(diagnostics.retry_attempts);
        fields["backoffMs"] = json!(diagnostics.backoff_ms);
        fields["retryStopReason"] = json!(diagnostics.stop_reason.as_str());
        fields["retryable"] = json!(diagnostics.retryable);
        if let Some(status) = diagnostics.http_status {
            fields["httpStatus"] = json!(status.as_u16());
        }
    }
    if let Some(usage) = resource_usage {
        fields["resourceUsage"] = json!(usage);
    }
    outcome
}

fn provider_status(status: u16) -> XErrorCode {
    match status {
        401 => XErrorCode::AuthInvalid,
        403 => XErrorCode::PermissionDenied,
        404 => XErrorCode::ResourceNotFound,
        429 => XErrorCode::RateLimited,
        _ => XErrorCode::UpstreamFailure,
    }
}

#[cfg(test)]
mod tests;
