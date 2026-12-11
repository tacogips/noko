use super::{RunArgs, execute};
use crate::{cli::exit::ExitStatus, composition::Composition};
use noko_httpx::{ClientOptions, HttpxClient, JsonPost, RedirectPolicy};
use serde_json::json;
use std::time::Duration;
use tokio_util::sync::CancellationToken;

pub(super) async fn run(
    args: &RunArgs,
    ctx: &Composition,
    cancel: &CancellationToken,
) -> ExitStatus {
    let fail = |message: &str, status| {
        eprintln!("{message}");
        status
    };
    let local = [
        (args.mock_scenario.is_some(), "--mock-scenario"),
        (!args.attachments.is_empty(), "--attach"),
        (args.allow_git_commit, "--allow-git-commit"),
        (args.allow_git_push, "--allow-git-push"),
        (args.session_store.is_some(), "--session-store"),
        (args.artifact_root.is_some(), "--artifact-root"),
        (args.working_dir.is_some(), "--working-dir"),
        (
            args.workflow_definition_dir.is_some(),
            "--workflow-definition-dir",
        ),
        (args.scope.is_some(), "--scope"),
        (args.resume_session_id.is_some(), "--resume-session-id"),
        (args.retry_failed_step, "--retry-failed-step"),
        (
            !args.acknowledge_interrupted.is_empty(),
            "--acknowledge-interrupted",
        ),
        (args.from_registry, "--from-registry"),
        (
            args.agent_silence_warning_ms.is_some(),
            "--agent-silence-warning-ms",
        ),
        (
            args.agent_silence_monitor_interval_ms.is_some(),
            "--agent-silence-monitor-interval-ms",
        ),
        (args.instance.is_some(), "--instance"),
        (args.instance_scope.is_some(), "--instance-scope"),
        (args.save_instance.is_some(), "--save-instance"),
    ];
    if let Some((_, flag)) = local.iter().find(|(enabled, _)| *enabled) {
        return fail(&format!("{flag} is local-only"), ExitStatus::Usage);
    }
    let raw = args.endpoint.as_deref().unwrap_or_default();
    let Ok(url) = url::Url::parse(raw) else {
        return fail("invalid --endpoint", ExitStatus::Usage);
    };
    let authority = raw
        .split_once("://")
        .map(|(_, x)| x.split(['/', '?', '#']).next().unwrap_or_default())
        .unwrap_or_default();
    let loopback = url.host_str().is_some_and(|host| {
        host.eq_ignore_ascii_case("localhost")
            || host
                .parse::<std::net::IpAddr>()
                .is_ok_and(|ip| ip.is_loopback())
    });
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none()
        || authority.contains('@')
        || (url.scheme() == "http" && !loopback)
    {
        return fail(
            "invalid --endpoint: http is permitted only for loopback and userinfo is forbidden",
            ExitStatus::Usage,
        );
    }
    if args.workflow_ref.contains(['/', '\\'])
        || args.workflow_ref.starts_with('.')
        || args.workflow_ref.ends_with(".json")
    {
        return fail(
            "remote workflow reference must be a name",
            ExitStatus::Usage,
        );
    }
    let token = if let Some(name) = &args.auth_token_env {
        match ctx.env.get(name).filter(|value| !value.is_empty()) {
            Some(value) => value.as_str(),
            None => {
                return fail(
                    "authentication environment variable is missing or empty",
                    ExitStatus::Failure,
                );
            }
        }
    } else if let Some(token) = args.auth_token.as_deref().filter(|value| !value.is_empty()) {
        token
    } else {
        return fail(
            "--auth-token or --auth-token-env is required",
            ExitStatus::Usage,
        );
    };
    let variables = match execute::variables(args) {
        Ok(value) => value,
        Err(error) => return fail(&error, ExitStatus::Usage),
    };
    let stall = &args.stall;
    let stall_json = (stall != &Default::default()).then(|| json!({"enabled":stall.enabled,"checkIntervalSeconds":stall.check_interval_seconds,"stallThresholdSeconds":stall.stall_threshold_seconds,"nudgeGraceSeconds":stall.nudge_grace_seconds,"strategy":stall.strategy.map(|s| match s { noko_workflow::model::StallStrategy::Nudge => "NUDGE", noko_workflow::model::StallStrategy::Rerun => "RERUN" }),"nudgePrompt":stall.nudge_prompt,"maxNudges":stall.max_nudges,"maxHandoverRestarts":stall.max_handover_restarts}));
    let mut body = json!({"query":"mutation Run($input: ExecuteWorkflowInput!, $options: ExecuteWorkflowOptionsInput) { executeWorkflow(input: $input, options: $options) { sessionId status exitCode } }", "variables":{"input":{"workflowName":args.workflow_ref,"topic":args.topic,"runtimeVariables":variables,"nodePatch":args.node_patch,"maxSteps":args.max_steps,"maxConcurrency":args.max_concurrency,"maxLoopIterations":args.max_loop_iterations,"disableDefaultLoopGuard":args.disable_default_loop_guard.then_some(true),"defaultTimeoutMs":args.default_timeout_ms,"stallRecovery":stall_json},"options":{"entryStep":args.entry_step}}});
    body.sort_all_objects();
    let body = body.to_string().into_bytes();
    let client = HttpxClient::new(client_options(args.timeout_ms));
    let request = client.post_json(
        JsonPost {
            url: &url,
            bearer: Some(token),
            body,
            max_response_bytes: 8 * 1024 * 1024,
        },
        cancel,
    );
    let timed_out = || {
        eprintln!("timed_out: server-side run continues");
        if args.output.as_deref() == Some("json") {
            let mut output = json!({"sessionId":null,"status":"timed_out","exitCode":1});
            output.sort_all_objects();
            println!("{output}");
        } else {
            println!("timed_out");
        }
        ExitStatus::Failure
    };
    let response = if let Some(ms) = args.timeout_ms {
        match tokio::time::timeout(Duration::from_millis(ms), request).await {
            Ok(result) => result,
            Err(_) => return timed_out(),
        }
    } else {
        request.await
    };
    if let Err(noko_httpx::HttpxError::Transport { source, .. }) = &response
        && (source.is::<tokio::time::error::Elapsed>()
            || source
                .downcast_ref::<std::io::Error>()
                .is_some_and(|error| error.kind() == std::io::ErrorKind::TimedOut))
    {
        return timed_out();
    }
    let response = match response {
        Ok(value) if (200..300).contains(&value.status) => value,
        _ => return fail("remote request failed", ExitStatus::Failure),
    };
    let value: serde_json::Value = match serde_json::from_slice(&response.body) {
        Ok(value) => value,
        Err(_) => return fail("invalid GraphQL response", ExitStatus::Failure),
    };
    if let Some(errors) = value
        .get("errors")
        .and_then(|v| v.as_array())
        .filter(|v| !v.is_empty())
    {
        for code in ["AUTONOMY_NOT_AVAILABLE", "TOPIC_POOL_NOT_ENABLED"] {
            if errors.iter().any(|error| {
                error
                    .pointer("/extensions/code")
                    .and_then(|value| value.as_str())
                    == Some(code)
            }) {
                return fail(code, ExitStatus::Failure);
            }
        }
        let unsupported = errors.iter().any(|e| {
            e.pointer("/extensions/code").and_then(|v| v.as_str()) == Some("UNSUPPORTED_OVERRIDE")
        });
        return fail(
            if unsupported {
                "UNSUPPORTED_OVERRIDE"
            } else {
                "GraphQL request failed"
            },
            if unsupported {
                ExitStatus::Usage
            } else {
                ExitStatus::Failure
            },
        );
    }
    let Some(payload) = value.pointer("/data/executeWorkflow") else {
        return fail("invalid GraphQL response", ExitStatus::Failure);
    };
    let status = payload
        .get("status")
        .and_then(|s| s.as_str())
        .unwrap_or("failed");
    if args.output.as_deref() == Some("json") {
        println!("{payload}");
    } else {
        println!("{status}");
    }
    if status.eq_ignore_ascii_case("completed") {
        ExitStatus::Success
    } else {
        ExitStatus::Failure
    }
}

fn client_options(timeout_ms: Option<u64>) -> ClientOptions {
    ClientOptions {
        timeout: timeout_ms.map(Duration::from_millis),
        redirect: RedirectPolicy::RefuseRedirects,
        ..Default::default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn client_timeout_follows_explicit_option() {
        assert_eq!(client_options(None).timeout, None);
        assert_eq!(
            client_options(Some(123)).timeout,
            Some(Duration::from_millis(123))
        );
    }
}
