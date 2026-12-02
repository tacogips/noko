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
                ProcrunError::InvalidCommand(_) | ProcrunError::Launch(_) => PluginLaunchError::sandbox_blocked("sandbox process launch failed"),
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

struct LeaseGuard {
    registry: PluginInvocationRegistry,
    lease: InvocationLease,
}
impl Drop for LeaseGuard {
    fn drop(&mut self) {
        self.registry.revoke(self.lease.invocation_id());
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn run_stream(
    registry: PluginInvocationRegistry,
    lease: InvocationLease,
    prepared: PreparedPluginLaunch,
    variables: Vec<(String, String)>,
    granted_env: Vec<(String, Zeroizing<String>)>,
    output: noko_sandbox::PluginStreamOutput,
    cancel: CancellationToken,
    deadline: Instant,
) -> Result<super::StreamExit, PluginLaunchError> {
    use std::sync::{
        Arc,
        atomic::{AtomicBool, AtomicU64, Ordering},
    };
    let guard = LeaseGuard { registry, lease };
    let accepted = Arc::new(AtomicU64::new(0));
    let accepted_sink = accepted.clone();
    let failed = Arc::new(AtomicBool::new(false));
    let failed_sink = failed.clone();
    let sink = output.sink;
    let output = noko_sandbox::PluginStreamOutput {
        max_line_bytes: output.max_line_bytes,
        sink: Arc::new(move |line| {
            if serde_json::from_slice::<serde_json::Value>(line).is_err() {
                failed_sink.store(true, Ordering::Relaxed);
                false
            } else {
                let delivered = sink(line);
                if delivered {
                    accepted_sink.fetch_add(1, Ordering::Relaxed);
                }
                delivered
            }
        }),
    };
    let token = guard.lease.token().expose_secret();
    let child = prepared.run_streaming_with_plugin_environment(
        variables,
        granted_env,
        token,
        output,
        &SystemProcessRunner,
        cancel.clone(),
    );
    tokio::pin!(child);
    let (result, deadline_hit) = tokio::select! {
        biased;
        _ = cancel.cancelled() => { let expired = Instant::now() >= deadline; (child.await, expired) }
        _ = tokio::time::sleep_until(deadline) => { cancel.cancel(); (child.await, true) }
        result = &mut child => (result, Instant::now() >= deadline),
    };
    if failed.load(Ordering::Relaxed) {
        return Err(PluginLaunchError::InvalidInput);
    }
    if deadline_hit {
        if let Err(error) = &result
            && !matches!(
                error,
                ProcrunError::Cancelled | ProcrunError::Timeout | ProcrunError::Launch(_)
            )
        {
            return Err(PluginLaunchError::CleanupFailed);
        }
        let (exit_code, signaled, discarded_oversized) = result.map_or((-1, true, 0), |r| {
            (r.exit_code, r.signaled, r.discarded_oversized_lines)
        });
        let records = accepted.load(Ordering::Relaxed);
        return Ok(super::StreamExit {
            exit_code,
            signaled,
            records,
            discarded_oversized,
            end: super::StreamEnd::Deadline,
        });
    }
    if cancel.is_cancelled() {
        return Err(PluginLaunchError::Cancelled);
    }
    let result = result.map_err(|error| match error {
        ProcrunError::Timeout => PluginLaunchError::Timeout,
        ProcrunError::Cancelled => PluginLaunchError::Cancelled,
        ProcrunError::Cleanup(_) | ProcrunError::OwnershipLost => PluginLaunchError::CleanupFailed,
        ProcrunError::InvalidCommand(_) | ProcrunError::Launch(_) => {
            PluginLaunchError::sandbox_blocked("sandbox process launch failed")
        }
        _ => PluginLaunchError::ProcessFailed,
    })?;
    Ok(super::StreamExit {
        exit_code: result.exit_code,
        signaled: result.signaled,
        records: accepted.load(Ordering::Relaxed),
        discarded_oversized: result.discarded_oversized_lines,
        end: super::StreamEnd::Exited,
    })
}

#[cfg(test)]
mod tests {
    use super::{LeaseGuard, scrub_stream};

    #[tokio::test]
    async fn stream_lease_guard_revokes_on_task_panic() {
        use crate::{
            auth::HttpBearerDispatch,
            invocation::{
                InvocationEntry, InvocationRegistration, ManifestEntry, PluginInvocationRegistry,
                ScopeSet,
            },
            manifest::PluginManifest,
        };
        use std::time::{Duration, Instant};
        use zeroize::Zeroizing;

        let manifest = PluginManifest::parse("id='fixture'\nname='Fixture'\nversion='1.0.0'\n[[events]]\nname='relay'\non=['source.stream']\nexecutable='bin/run'\nmode='stream'\n").unwrap();
        let registry = PluginInvocationRegistry::new();
        let now = Instant::now();
        let lease = registry
            .issue(
                InvocationRegistration {
                    entry: InvocationEntry::for_manifest(&manifest, ManifestEntry::Event("relay"))
                        .unwrap(),
                    workflow_session_id: None,
                    caller_ceiling: ScopeSet::default(),
                    confinement_established: true,
                    expires_at: now + Duration::from_secs(30),
                },
                now,
            )
            .unwrap();
        let token = Zeroizing::new(lease.token().expose_secret().to_owned());
        let task_registry = registry.clone();
        let task = tokio::spawn(async move {
            let _guard = LeaseGuard {
                registry: task_registry,
                lease,
            };
            panic!("synthetic stream task panic");
        });
        assert!(task.await.unwrap_err().is_panic());
        assert!(matches!(
            registry.dispatch_http_bearer(Some(&token), Instant::now()),
            HttpBearerDispatch::Unauthorized
        ));
    }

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
