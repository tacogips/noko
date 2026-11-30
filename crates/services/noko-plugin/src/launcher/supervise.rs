use noko_procrun::{ProcrunError, RunResult, SystemProcessRunner};
use noko_redact::REDACTED_MARKER;
use noko_sandbox::PreparedPluginLaunch;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

use crate::invocation::{InvocationLease, PluginInvocationRegistry};

use super::{BuildRuntime, PluginLaunchError, PluginProcessOutput};

pub(super) fn check_time(
    cancel: &CancellationToken,
    deadline: Instant,
) -> Result<(), PluginLaunchError> {
    if cancel.is_cancelled() {
        return Err(PluginLaunchError::Cancelled);
    }
    if Instant::now() >= deadline {
        return Err(PluginLaunchError::Timeout);
    }
    Ok(())
}

pub(super) async fn run(
    registry: PluginInvocationRegistry,
    lease: InvocationLease,
    prepared: PreparedPluginLaunch,
    variables: Vec<(String, String)>,
    cancel: CancellationToken,
    deadline: Instant,
    runtime: Option<BuildRuntime>,
) -> Result<PluginProcessOutput, PluginLaunchError> {
    check_time(&cancel, deadline)?;
    let token = lease.token().expose_secret();
    let child = prepared.run_with_plugin_environment(
        variables,
        token,
        &SystemProcessRunner,
        cancel.clone(),
    );
    tokio::pin!(child);
    let result = tokio::select! {
        biased;
        _ = cancel.cancelled() => {
            registry.revoke(lease.invocation_id());
            discard_during_cleanup(child.await, token.as_bytes())?;
            Err(PluginLaunchError::Cancelled)
        }
        _ = tokio::time::sleep_until(deadline) => {
            registry.revoke(lease.invocation_id());
            cancel.cancel();
            discard_during_cleanup(child.await, token.as_bytes())?;
            Err(PluginLaunchError::Timeout)
        }
        result = &mut child => {
            registry.revoke(lease.invocation_id());
            result.map(|result| scrub(result, token.as_bytes())).map_err(|error| match error {
                ProcrunError::Timeout => PluginLaunchError::Timeout,
                ProcrunError::Cancelled => PluginLaunchError::Cancelled,
                ProcrunError::Cleanup(_) | ProcrunError::OwnershipLost => PluginLaunchError::CleanupFailed,
                ProcrunError::InvalidCommand(_) | ProcrunError::Launch(_) => PluginLaunchError::SandboxUnavailable,
                _ => PluginLaunchError::ProcessFailed,
            })
        }
    };
    if let Some(runtime) = runtime {
        runtime.finish()?;
    }
    result
}

fn discard_during_cleanup(
    result: Result<RunResult, ProcrunError>,
    token: &[u8],
) -> Result<(), PluginLaunchError> {
    match result {
        Ok(output) => {
            let _ = scrub(output, token);
            Ok(())
        }
        Err(ProcrunError::Cancelled | ProcrunError::Timeout | ProcrunError::Launch(_)) => Ok(()),
        Err(_) => Err(PluginLaunchError::CleanupFailed),
    }
}

fn scrub(result: RunResult, token: &[u8]) -> PluginProcessOutput {
    let RunResult {
        stdout,
        stderr,
        exit_code,
        signaled,
        truncated,
        ..
    } = result;
    PluginProcessOutput {
        stdout: scrub_stream(stdout, token, truncated),
        stderr: scrub_stream(stderr, token, truncated),
        exit_code,
        signaled,
        truncated,
    }
}

fn scrub_stream(bytes: Vec<u8>, token: &[u8], truncated: bool) -> Vec<u8> {
    let owned = Zeroizing::new(bytes);
    let mut remaining: &[u8] = &owned;
    let mut output = Vec::with_capacity(remaining.len());
    while let Some(offset) = remaining
        .windows(token.len())
        .position(|window| window == token)
    {
        output.extend_from_slice(&remaining[..offset]);
        output.extend_from_slice(REDACTED_MARKER.as_bytes());
        remaining = &remaining[offset + token.len()..];
    }
    if truncated
        && let Some(length) = (1..token.len().min(remaining.len() + 1))
            .rev()
            .find(|&length| remaining.ends_with(&token[..length]))
    {
        output.extend_from_slice(&remaining[..remaining.len() - length]);
        output.extend_from_slice(REDACTED_MARKER.as_bytes());
    } else {
        output.extend_from_slice(remaining);
    }
    output
}

#[cfg(test)]
mod tests {
    use super::scrub_stream;

    #[test]
    fn scrubs_bearer_bytes_and_incomplete_retained_tail() {
        let token = b"noko_plg_fictional-test-value";
        let mut raw = b"first: ".to_vec();
        raw.extend_from_slice(token);
        raw.extend_from_slice(
            b"
next: noko_plg_fic",
        );
        assert_eq!(
            scrub_stream(raw, token, true),
            b"first: [REDACTED]
next: [REDACTED]"
        );
    }
}
