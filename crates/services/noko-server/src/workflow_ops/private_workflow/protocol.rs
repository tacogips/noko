//! Private workflow wire protocol shared with the future guest worker.
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use noko_procrun::{CommandSpec, RunResult};
use noko_sandbox::worker::{
    WorkerFailure as WireFailure, WorkerFailureCode, WorkerOutput as WireOutput,
};
use serde::{Deserialize, Serialize};

use super::host::{WorkerFailure, WorkerOutput, WorkerRequest};

const MAX_RECORD: usize = 64 * 1024 * 1024;
const APPLE_EPOCH: u64 = 978_307_200;
const COMMAND: &str = "__noko-private-workflow-worker";

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Request<'a> {
    version: u8,
    plan: &'a super::plan::Plan,
    deadline: f64,
    environment: &'a std::collections::BTreeMap<String, String>,
    credentials: Vec<Credential<'a>>,
    capabilities: &'a [Capability],
}

/// Exact worker capabilities provisioned by the host, never workflow input.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct Capability {
    pub backend: String,
    pub model: String,
}

pub(super) fn valid_capabilities(capabilities: &[Capability]) -> bool {
    !capabilities.is_empty()
        && capabilities.len() <= 32
        && capabilities.iter().all(|cap| {
            [&cap.backend, &cap.model].iter().all(|s| {
                !s.is_empty()
                    && s.len() <= 128
                    && s.bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"._-/".contains(&b))
            })
        })
        && capabilities
            .iter()
            .enumerate()
            .all(|(i, cap)| !capabilities[..i].contains(cap))
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Credential<'a> {
    home_path: &'a str,
    value: &'a str,
}

struct Bounded(Vec<u8>);
impl std::io::Write for Bounded {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        if bytes.len() > MAX_RECORD - self.0.len() {
            return Err(std::io::ErrorKind::InvalidData.into());
        }
        self.0.extend_from_slice(bytes);
        Ok(bytes.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

pub(super) fn command(
    executable: &std::path::Path,
    request: &WorkerRequest,
    deadline: Instant,
    capabilities: &[Capability],
) -> Result<CommandSpec, WorkerFailure> {
    if request.version != 2 || !valid_capabilities(capabilities) {
        return Err(WorkerFailure::Transport);
    }
    if !executable.is_absolute()
        || executable.components().any(|c| {
            !matches!(
                c,
                std::path::Component::RootDir | std::path::Component::Normal(_)
            )
        })
    {
        return Err(WorkerFailure::Transport);
    }
    let remaining = deadline
        .checked_duration_since(Instant::now())
        .ok_or(WorkerFailure::Timeout)?;
    let absolute = SystemTime::now()
        .checked_add(remaining)
        .ok_or(WorkerFailure::Timeout)?;
    let epoch = UNIX_EPOCH + Duration::from_secs(APPLE_EPOCH);
    let seconds = absolute
        .duration_since(epoch)
        .map_err(|_| WorkerFailure::Transport)?
        .as_secs_f64();
    let wire = Request {
        version: 3,
        plan: &request.plan,
        deadline: seconds,
        environment: &request.environment,
        capabilities,
        credentials: request
            .credentials
            .iter()
            .map(|(home_path, value)| Credential { home_path, value })
            .collect(),
    };
    let mut frame = Bounded(Vec::new());
    serde_json::to_writer(&mut frame, &wire).map_err(|_| WorkerFailure::Transport)?;
    frame.0.push(b'\n');
    let mut command = CommandSpec::new(executable);
    command.args.push(COMMAND.into());
    command.stdin = Some(frame.0);
    command.inherit_env = false;
    command.output_limit = Some((MAX_RECORD + 1) as u64);
    command.deadline = Some(absolute.into());
    Ok(command)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Reply {
    version: u8,
    capabilities: Vec<Capability>,
    kind: String,
    output: Option<WireOutput>,
    failure: Option<WireFailure>,
}

pub(super) fn reply(
    result: &RunResult,
    expected_model: &str,
    capabilities: &[Capability],
) -> Result<WorkerOutput, WorkerFailure> {
    if result.exit_code != 0
        || result.signaled
        || result.truncated
        || result.stdout_invalid_utf8
        || result.stdout.len() > MAX_RECORD
    {
        return Err(WorkerFailure::InvalidOutput);
    }
    let reply: Reply =
        serde_json::from_slice(&result.stdout).map_err(|_| WorkerFailure::InvalidOutput)?;
    if reply.version != 3 || reply.capabilities != capabilities {
        return Err(WorkerFailure::InvalidOutput);
    }
    match (reply.kind.as_str(), reply.output, reply.failure) {
        ("result", Some(output), None)
            if output.provider == "noko"
                && output.model == expected_model
                && output.prompt_text.is_empty()
                && output.completion_passed
                && output.usage.is_none()
                && output.when.len() == 1
                && output.when.get("always") == Some(&true) =>
        {
            Ok(WorkerOutput {
                root_output: output.payload.into(),
                provider: output.provider,
                model: output.model,
                prompt_text: output.prompt_text,
                vendor_session_id: None,
                usage: None,
            })
        }
        ("failure", None, Some(failure))
            if failure.message == "ephemeral agent execution failed"
                && failure.is_retryable.is_none()
                && failure.retry_after_seconds.is_none() =>
        {
            Err(match failure.code {
                WorkerFailureCode::Timeout => WorkerFailure::Timeout,
                WorkerFailureCode::InvalidOutput => WorkerFailure::InvalidOutput,
                _ => WorkerFailure::Execution,
            })
        }
        _ => Err(WorkerFailure::InvalidOutput),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::collections::BTreeMap;

    fn request() -> WorkerRequest {
        WorkerRequest {
            version: 2,
            plan: super::super::plan::Plan::parse(
                json!({"workflowId":"child", "outputSchema":{"type":"object"}}),
            )
            .unwrap(),
            environment: BTreeMap::from([("SAFE".into(), "value".into())]),
            credentials: BTreeMap::from([(".config/token".into(), "synthetic".into())]),
        }
    }

    fn capabilities() -> Vec<Capability> {
        vec![Capability {
            backend: "synthetic".into(),
            model: "test".into(),
        }]
    }

    #[test]
    fn command_has_exact_arguments_and_private_stdin() {
        let command = command(
            std::path::Path::new("/opt/noko/noko"),
            &request(),
            Instant::now() + Duration::from_secs(20),
            &capabilities(),
        )
        .unwrap();
        assert_eq!(command.path, std::path::Path::new("/opt/noko/noko"));
        assert_eq!(command.args, ["__noko-private-workflow-worker"]);
        assert!(!command.inherit_env);
        assert!(command.env.is_empty());
        assert_eq!(command.output_limit, Some((MAX_RECORD + 1) as u64));
        let stdin = command.stdin.unwrap();
        assert_eq!(stdin.last(), Some(&b'\n'));
        let value: serde_json::Value = serde_json::from_slice(&stdin).unwrap();
        assert_eq!(value["version"], 3);
        assert_eq!(
            value["capabilities"],
            json!([{"backend":"synthetic","model":"test"}])
        );
        assert!(value["deadline"].as_f64().unwrap() > 0.0);
        assert_eq!(
            value["credentials"],
            json!([{"homePath":".config/token","value":"synthetic"}])
        );
        assert_eq!(value["environment"], json!({"SAFE":"value"}));
    }

    #[test]
    fn accepts_one_private_result_and_rejects_bad_frames() {
        let good = json!({"version":3,"capabilities":[{"backend":"synthetic","model":"test"}],"kind":"result","output":{"provider":"noko","model":"child","promptText":"","completionPassed":true,"payload":{"ok":true}}});
        let mut result = RunResult {
            stdout: serde_json::to_vec(&good).unwrap(),
            ..RunResult::default()
        };
        assert_eq!(
            reply(&result, "child", &capabilities())
                .unwrap()
                .root_output,
            json!({"ok":true})
        );
        assert!(reply(&result, "other", &capabilities()).is_err());
        assert!(reply(&result, "child", &[]).is_err());
        assert!(!valid_capabilities(&[]));
        assert!(!valid_capabilities(&[Capability {
            backend: "".into(),
            model: "test".into()
        }]));
        assert!(!valid_capabilities(&[
            capabilities()[0].clone(),
            capabilities()[0].clone()
        ]));
        result.stdout.extend_from_slice(b"\n{}\n");
        assert!(reply(&result, "child", &capabilities()).is_err());
        result.stdout = serde_json::to_vec(&good).unwrap();
        result.truncated = true;
        assert!(reply(&result, "child", &capabilities()).is_err());
        result.truncated = false;
        result.exit_code = 112;
        assert!(reply(&result, "child", &capabilities()).is_err());
    }
}
