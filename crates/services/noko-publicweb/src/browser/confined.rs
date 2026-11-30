//! Interactive, confined implementation of the browser bridge.
use super::{
    BrowserBridge, BrowserError, GuardedFetch, MAX_RESPONSE_BYTES, Mediator, RouteRequest,
    StagedBridge,
};
use base64::{Engine, engine::general_purpose::STANDARD};
use noko_procrun::{InteractiveChild, ShutdownProof};
use noko_sandbox::{
    AdmissionLease, AdmissionPool, BrowserLaunch, BrowserLaunchError, BrowserStageCreateError,
    BrowserStageParent, HostPaths, spawn_browser_bridge,
};
use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, future::Future, path::PathBuf, pin::Pin, time::Duration};
use tokio::{
    io::{AsyncBufRead, AsyncBufReadExt, copy, sink},
    time::{Instant, sleep_until, timeout_at},
};
use tokio_util::task::AbortOnDropHandle;

const MAX_FRAME: usize = 512 * 1024;
const MAX_REPLY: usize = 3 * 1024 * 1024;
const EXIT_GRACE: Duration = Duration::from_secs(2);
const STOP_GRACE: Duration = Duration::from_millis(500);
const STAGE_CAPACITY: u8 = 8;
const POOL_DIRECTORY: &str = "publicweb-browser-admission";

/// Host-owned interpreter and approved read-only runtime roots.
pub struct ConfinedBrowserBridge {
    pub python: PathBuf,
    pub dependency_roots: Vec<PathBuf>,
    /// Canonical read-only browser installation root.
    pub chromium_cache: PathBuf,
    pub stage_parent: PathBuf,
    pub app_root: PathBuf,
    pub owner_home: PathBuf,
    #[cfg(test)]
    fixture: Option<&'static str>,
    #[cfg(test)]
    stage_failure: Option<bool>,
}
#[derive(Serialize)]
struct Config<'a> {
    url: &'a str,
    timeout_ms: u64,
    wait_ms: u64,
    max_text_chars: usize,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
#[serde(untagged)]
enum Frame {
    Route {
        url: String,
        method: String,
        resource_type: String,
        main_navigation: bool,
    },
    Result {
        result: String,
    },
}
#[derive(Serialize)]
struct Reply {
    ok: bool,
    status: u16,
    headers: BTreeMap<String, String>,
    body: String,
}

struct Running {
    child: InteractiveChild,
    lifecycle: StageLifecycle,
    #[cfg(target_os = "linux")]
    witness: Option<noko_sandbox::browser_witness::BrowserNamespaceWitness>,
}

// An armed lease remains charged on every ambiguous exit, including dropped futures
// and panicking blocking tasks. Only exact retirement after shutdown clears it.
struct StageLifecycle {
    stage: StagedBridge,
    lease: AdmissionLease,
    unlaunched: bool,
}

impl StageLifecycle {
    fn mark_launching(
        &mut self,
        cancel: &tokio_util::sync::CancellationToken,
        deadline: Instant,
    ) -> Result<(), BrowserError> {
        if cancel.is_cancelled() || Instant::now() >= deadline {
            return Err(BrowserError::Failed);
        }
        self.unlaunched = false;
        Ok(())
    }

    async fn reserve(
        bridge: &ConfinedBrowserBridge,
        mediator_cancel: &tokio_util::sync::CancellationToken,
        deadline: Instant,
    ) -> Result<Self, BrowserError> {
        let app_path = bridge.app_root.clone();
        let stage_path = bridge.stage_parent.clone();
        let token = mediator_cancel.clone();
        let prepared = tokio::task::spawn_blocking(move || {
            if token.is_cancelled() || Instant::now() >= deadline {
                return Err(BrowserError::Failed);
            }
            let parent_path =
                std::fs::canonicalize(&stage_path).map_err(|_| BrowserError::Unavailable)?;
            let app = std::fs::canonicalize(&app_path).map_err(|_| BrowserError::Unavailable)?;
            let app_authority =
                BrowserStageParent::open(&app).map_err(|_| BrowserError::Unavailable)?;
            let parent =
                BrowserStageParent::open(&parent_path).map_err(|_| BrowserError::Unavailable)?;
            if app.join(POOL_DIRECTORY).starts_with(&parent_path) {
                return Err(BrowserError::Unavailable);
            }
            let pool_path = app.join(POOL_DIRECTORY);
            let pool = AdmissionPool::new(
                &pool_path,
                STAGE_CAPACITY,
                Duration::from_secs(1),
                Duration::ZERO,
            )
            .map_err(|_| BrowserError::Unavailable)?
            .with_fenced_slot_quarantine();
            let pool_authority =
                BrowserStageParent::open(&pool_path).map_err(|_| BrowserError::Unavailable)?;
            app_authority
                .validate()
                .map_err(|_| BrowserError::Unavailable)?;
            Ok((pool, parent, app_authority, pool_authority))
        });
        let (pool, parent, app_authority, pool_authority) = tokio::select! {
            biased;
            () = mediator_cancel.cancelled() => return Err(BrowserError::Failed),
            () = sleep_until(deadline) => return Err(BrowserError::Failed),
            result = prepared => result.map_err(|_| BrowserError::Unavailable)??,
        };
        let lease = pool
            .acquire(1, deadline, mediator_cancel)
            .await
            .map_err(|_| BrowserError::Unavailable)?;
        let token = mediator_cancel.clone();
        #[cfg(test)]
        let stage_failure = bridge.stage_failure;
        let setup = tokio::task::spawn_blocking(move || {
            let mut lease = lease;
            if token.is_cancelled() || Instant::now() >= deadline {
                return Err(BrowserError::Failed);
            }
            app_authority
                .validate()
                .map_err(|_| BrowserError::Unavailable)?;
            pool_authority
                .validate()
                .map_err(|_| BrowserError::Unavailable)?;
            parent.validate().map_err(|_| BrowserError::Unavailable)?;
            lease
                .arm_fail_stop()
                .map_err(|_| BrowserError::Unavailable)?;
            if token.is_cancelled() || Instant::now() >= deadline {
                lease
                    .confirm_stopped(ShutdownProof::ConfirmedStopped)
                    .map_err(|_| BrowserError::Failed)?;
                return Err(BrowserError::Failed);
            }
            if app_authority.validate().is_err()
                || pool_authority.validate().is_err()
                || parent.validate().is_err()
            {
                lease
                    .confirm_stopped(ShutdownProof::ConfirmedStopped)
                    .map_err(|_| BrowserError::Failed)?;
                return Err(BrowserError::Unavailable);
            }
            #[cfg(test)]
            let created = match stage_failure {
                Some(false) => Err(BrowserStageCreateError::NoStage(std::io::Error::other(
                    "injected pre-create failure",
                ))),
                Some(true) => {
                    let stage = parent
                        .create_classified()
                        .map_err(|_| BrowserError::Unavailable)?;
                    drop(stage);
                    Err(BrowserStageCreateError::Uncertain(std::io::Error::other(
                        "injected ambiguous failure",
                    )))
                }
                None => parent.create_classified(),
            };
            #[cfg(not(test))]
            let created = parent.create_classified();
            let pinned = match created {
                Ok(stage) => stage,
                Err(BrowserStageCreateError::NoStage(_)) => {
                    lease
                        .confirm_stopped(ShutdownProof::ConfirmedStopped)
                        .map_err(|_| BrowserError::Unavailable)?;
                    return Err(BrowserError::Unavailable);
                }
                Err(BrowserStageCreateError::Uncertain(_)) => {
                    return Err(BrowserError::Unavailable);
                }
            };
            let stage = StagedBridge {
                script: pinned.script(),
                pinned,
                cleanup_on_drop: false,
            };
            Ok(Self {
                stage,
                lease,
                unlaunched: true,
            })
        });
        tokio::select! {
            biased;
            () = mediator_cancel.cancelled() => Err(BrowserError::Failed),
            () = sleep_until(deadline) => Err(BrowserError::Failed),
            result = setup => result.map_err(|_| BrowserError::Failed)?,
        }
    }
}

impl Drop for StageLifecycle {
    fn drop(&mut self) {
        if self.unlaunched && self.stage.pinned.retire().is_ok() {
            let _ = self.lease.confirm_stopped(ShutdownProof::ConfirmedStopped);
        }
    }
}

impl BrowserBridge for ConfinedBrowserBridge {
    fn render<'a, F: GuardedFetch + Sync>(
        &'a self,
        url: &'a str,
        wait: Duration,
        max_text_chars: usize,
        mediator: &'a mut Mediator<'_, F>,
    ) -> Pin<Box<dyn Future<Output = Result<String, BrowserError>> + Send + 'a>> {
        Box::pin(async move {
            if url.len() > 4096 || max_text_chars == 0 || max_text_chars > 20_000 {
                return Err(BrowserError::Blocked);
            }
            let initial = mediator
                .route(RouteRequest {
                    url,
                    method: "GET",
                    resource_type: "document",
                })
                .await?;
            let final_url = crate::url::parse_destination(&initial.url, &[])
                .map_err(|_| BrowserError::Blocked)?;
            let mut request_url = final_url.clone();
            request_url.set_fragment(None);
            let mut initial = Some(initial);
            let mut lifecycle =
                StageLifecycle::reserve(self, mediator.cancel, mediator.deadline).await?;
            lifecycle.mark_launching(mediator.cancel, mediator.deadline)?;
            let stage = &lifecycle.stage;
            #[cfg(test)]
            let fixture_child = if let Some(fixture) = self.fixture {
                use std::os::unix::fs::PermissionsExt;
                let path = stage.script();
                std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))
                    .map_err(|_| BrowserError::Failed)?;
                std::fs::write(path, fixture).map_err(|_| BrowserError::Failed)?;
                std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o400))
                    .map_err(|_| BrowserError::Failed)?;
                let mut command = noko_procrun::CommandSpec::new(&self.python);
                command.inherit_env = false;
                command.args = vec![
                    "-I".into(),
                    "-u".into(),
                    path.to_str().ok_or(BrowserError::Failed)?.into(),
                ];
                Some(
                    noko_procrun::SystemProcessRunner
                        .spawn_interactive(command)
                        .map_err(|_| BrowserError::Unavailable)?,
                )
            } else {
                None
            };
            #[cfg(not(test))]
            let fixture_child: Option<InteractiveChild> = None;
            // Dropping a future can kill the original process group, but cannot attest to
            // detached descendants. Keep the private stage until normal shutdown is verified.
            let (child, needs_witness) = if let Some(child) = fixture_child {
                (child, false)
            } else {
                let host = HostPaths {
                    app_root: self.app_root.clone(),
                    owner_home: self.owner_home.clone(),
                    state_dir: stage.directory().to_owned(),
                };
                let launch = spawn_browser_bridge(
                    BrowserLaunch {
                        executable: &self.python,
                        script: stage.script(),
                        stage: &stage.pinned,
                        host: &host,
                        dependency_roots: &self.dependency_roots,
                        chromium_cache: &self.chromium_cache,
                    },
                    mediator.cancel.clone(),
                );
                let outcome = tokio::select! { result = launch => result, () = mediator.cancel.cancelled() => return Err(BrowserError::Failed), () = tokio::time::sleep_until(mediator.deadline) => return Err(BrowserError::Failed) };
                match outcome {
                    Ok(child) => (child, true),
                    Err(error) => {
                        if matches!(error, BrowserLaunchError::Unavailable) {
                            retire_stage(lifecycle, Instant::now() + STOP_GRACE).await?;
                        }
                        return Err(BrowserError::Unavailable);
                    }
                }
            };
            // The child moves into the blocking operation, so a cancelled or dropped
            // consumer cannot orphan it during synchronous /proc inspection. The
            // stage remains fail-closed if the handoff does not complete.
            #[cfg(target_os = "linux")]
            let (child, witness) = if needs_witness {
                let deadline = mediator.deadline.into_std();
                let acquisition = tokio::task::spawn_blocking(move || {
                    let witness = noko_sandbox::browser_witness::acquire(&child, deadline);
                    (child, witness)
                });
                let (child, witness) = tokio::select! {
                    biased;
                    () = mediator.cancel.cancelled() => return Err(BrowserError::Failed),
                    () = sleep_until(mediator.deadline) => return Err(BrowserError::Failed),
                    result = acquisition => result.map_err(|_| BrowserError::Failed)?,
                };
                (child, Some(witness.map_err(|_| BrowserError::Unavailable)?))
            } else {
                (child, None)
            };
            #[cfg(not(target_os = "linux"))]
            let _ = needs_witness;
            let mut running = Running {
                child,
                lifecycle,
                #[cfg(target_os = "linux")]
                witness,
            };
            let mut stdout = running.child.take_stdout().ok_or(BrowserError::Failed)?;
            let mut stderr = running.child.take_stderr().ok_or(BrowserError::Failed)?;
            let mut drain = AbortOnDropHandle::new(tokio::spawn(async move {
                copy(&mut stderr, &mut sink()).await
            }));
            let remaining = mediator.deadline.saturating_duration_since(Instant::now());
            if remaining < Duration::from_millis(1) {
                return Err(BrowserError::Failed);
            }
            let cfg = Config {
                url: final_url.as_str(),
                timeout_ms: remaining.as_millis().min(u64::MAX as u128) as u64,
                wait_ms: wait.as_millis().min(u64::MAX as u128) as u64,
                max_text_chars,
            };
            let cancel = mediator.cancel.clone();
            let deadline = mediator.deadline;
            let operation = async {
                write_json(&mut running.child, &cfg).await?;
                loop {
                    let bytes = read_frame(&mut stdout).await?;
                    let frame: Frame =
                        serde_json::from_slice(&bytes).map_err(|_| BrowserError::Failed)?;
                    match frame {
                        Frame::Result { result } => {
                            if result.chars().count() > max_text_chars {
                                return Err(BrowserError::Failed);
                            }
                            return Ok(result);
                        }
                        Frame::Route {
                            url,
                            method,
                            resource_type,
                            main_navigation,
                        } => {
                            if url.len() > 4096 || method.len() > 16 || resource_type.len() > 64 {
                                return Err(BrowserError::Failed);
                            }
                            let response = if main_navigation && initial.is_some() {
                                if method != "GET"
                                    || resource_type != "document"
                                    || url != request_url.as_str()
                                {
                                    return Err(BrowserError::Failed);
                                }
                                initial.take().ok_or(BrowserError::Failed)
                            } else {
                                mediator
                                    .route(RouteRequest {
                                        url: &url,
                                        method: &method,
                                        resource_type: &resource_type,
                                    })
                                    .await
                            };
                            let reply = match response {
                                Ok(response) => {
                                    if response.body.len() > MAX_RESPONSE_BYTES {
                                        return Err(BrowserError::Failed);
                                    }
                                    let mut headers = BTreeMap::new();
                                    let mut header_bytes = 0usize;
                                    for (name, value) in &response.headers {
                                        if name == hyper::header::SET_COOKIE {
                                            continue;
                                        }
                                        let value =
                                            value.to_str().map_err(|_| BrowserError::Failed)?;
                                        header_bytes = header_bytes
                                            .saturating_add(name.as_str().len() + value.len());
                                        if header_bytes > 65_536 {
                                            return Err(BrowserError::Failed);
                                        }
                                        headers.insert(name.as_str().to_owned(), value.to_owned());
                                    }
                                    Reply {
                                        ok: true,
                                        status: response.status,
                                        headers,
                                        body: STANDARD.encode(response.body),
                                    }
                                }
                                Err(BrowserError::Blocked) => Reply {
                                    ok: false,
                                    status: 0,
                                    headers: BTreeMap::new(),
                                    body: String::new(),
                                },
                                Err(error) => return Err(error),
                            };
                            write_json(&mut running.child, &reply).await?;
                        }
                    }
                }
            };
            let result = tokio::select! {
                biased;
                () = cancel.cancelled() => Err(BrowserError::Failed),
                () = sleep_until(deadline) => Err(BrowserError::Failed),
                result = operation => result,
            };
            let result = match result {
                Ok(text) => {
                    // The admitted bridge sends its terminal frame only after browser.close()
                    // and after Playwright's driver transport exits. Require natural zero exit,
                    // EOF without additional output, and a drained original process group.
                    let exit_deadline = deadline.min(Instant::now() + EXIT_GRACE);
                    let complete = async {
                        let status = running.child.wait_for_exit().await;
                        if !status.is_ok_and(|status| status.success())
                            || !stdout.fill_buf().await.is_ok_and(|bytes| bytes.is_empty())
                            || !matches!((&mut drain).await, Ok(Ok(_)))
                        {
                            return Err(BrowserError::Failed);
                        }
                        #[cfg(target_os = "linux")]
                        if needs_witness {
                            let witness = running.witness.as_ref().ok_or(BrowserError::Failed)?;
                            wait_for_namespace_exit(witness).await?;
                        }
                        Ok(text)
                    };
                    tokio::select! {
                        biased;
                        () = cancel.cancelled() => Err(BrowserError::Failed),
                        () = sleep_until(exit_deadline) => Err(BrowserError::Failed),
                        result = complete => result,
                    }
                }
                Err(error) => Err(error),
            };
            if result.is_ok() {
                retire_stage(running.lifecycle, deadline.min(Instant::now() + STOP_GRACE)).await?;
            } else {
                let stop_deadline = Instant::now() + STOP_GRACE;
                let stopped = timeout_at(stop_deadline, async {
                    running
                        .child
                        .shutdown(Duration::from_millis(100))
                        .await
                        .map_err(|_| BrowserError::Failed)?;
                    #[cfg(target_os = "linux")]
                    {
                        let witness = running.witness.as_ref().ok_or(BrowserError::Failed)?;
                        wait_for_namespace_exit(witness).await
                    }
                    #[cfg(not(target_os = "linux"))]
                    Err::<(), _>(BrowserError::Failed)
                })
                .await;
                // Group shutdown alone does not prove that detached Chromium
                // descendants stopped. Keep the pinned stage on uncertainty.
                if matches!(stopped, Ok(Ok(()))) {
                    let _ = retire_stage(running.lifecycle, stop_deadline).await;
                }
            }
            result
        })
    }
}
// A timed-out or cancelled caller cannot discard directory authority. Once
// submitted, the blocking job owns the pin until cleanup succeeds or fails.
async fn retire_stage(
    mut lifecycle: StageLifecycle,
    deadline: Instant,
) -> Result<(), BrowserError> {
    let retirement = tokio::task::spawn_blocking(move || {
        lifecycle.unlaunched = false;
        lifecycle
            .stage
            .pinned
            .retire()
            .map_err(|_| BrowserError::Failed)?;
        lifecycle
            .lease
            .confirm_stopped(ShutdownProof::ConfirmedStopped)
            .map_err(|_| BrowserError::Failed)
    });
    match timeout_at(deadline, retirement).await {
        Ok(Ok(Ok(()))) => Ok(()),
        _ => Err(BrowserError::Failed),
    }
}

#[cfg(target_os = "linux")]
async fn wait_for_namespace_exit(
    witness: &noko_sandbox::browser_witness::BrowserNamespaceWitness,
) -> Result<(), BrowserError> {
    while !witness.exited().map_err(|_| BrowserError::Failed)? {
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    Ok(())
}

async fn write_json<T: Serialize>(
    child: &mut InteractiveChild,
    value: &T,
) -> Result<(), BrowserError> {
    let mut bytes = serde_json::to_vec(value).map_err(|_| BrowserError::Failed)?;
    if bytes.len() > MAX_REPLY {
        return Err(BrowserError::Failed);
    }
    bytes.push(b'\n');
    child
        .write_stdin(&bytes)
        .await
        .map_err(|_| BrowserError::Failed)
}
async fn read_frame(reader: &mut (impl AsyncBufRead + Unpin)) -> Result<Vec<u8>, BrowserError> {
    let mut result = Vec::new();
    loop {
        let data = reader.fill_buf().await.map_err(|_| BrowserError::Failed)?;
        if data.is_empty() {
            return Err(BrowserError::Failed);
        }
        let end = data.iter().position(|&b| b == b'\n');
        let n = end.map_or(data.len(), |n| n + 1);
        if result.len().saturating_add(n) > MAX_FRAME {
            return Err(BrowserError::Failed);
        }
        result.extend_from_slice(&data[..n]);
        reader.consume(n);
        if end.is_some() {
            return Ok(result);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(unix)]
    #[tokio::test]
    async fn durable_stage_admission_reuses_only_verified_retirement() {
        let (bridge, root) = fixture_bridge("");
        let cancel = tokio_util::sync::CancellationToken::new();
        let deadline = || Instant::now() + Duration::from_secs(3);
        let first = StageLifecycle::reserve(&bridge, &cancel, deadline())
            .await
            .unwrap();
        let second = StageLifecycle::reserve(&bridge, &cancel, deadline())
            .await
            .unwrap();
        assert_eq!(std::fs::read_dir(&bridge.stage_parent).unwrap().count(), 2);
        retire_stage(first, deadline()).await.unwrap();
        retire_stage(second, deadline()).await.unwrap();
        let mut abandoned = StageLifecycle::reserve(&bridge, &cancel, deadline())
            .await
            .unwrap();
        abandoned.unlaunched = false;
        drop(abandoned);
        for _ in 0..3 {
            let healthy = StageLifecycle::reserve(&bridge, &cancel, deadline())
                .await
                .unwrap();
            retire_stage(healthy, deadline()).await.unwrap();
            assert_eq!(std::fs::read_dir(&bridge.stage_parent).unwrap().count(), 1);
        }
        std::fs::remove_dir_all(root).unwrap();
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn expired_cancelled_and_invalid_parent_do_not_fence() {
        use std::os::unix::fs::PermissionsExt;
        let (bridge, root) = fixture_bridge("");
        let cancel = tokio_util::sync::CancellationToken::new();
        assert!(
            StageLifecycle::reserve(&bridge, &cancel, Instant::now())
                .await
                .is_err()
        );
        cancel.cancel();
        assert!(
            StageLifecycle::reserve(&bridge, &cancel, Instant::now() + Duration::from_secs(2))
                .await
                .is_err()
        );
        let cancel = tokio_util::sync::CancellationToken::new();
        std::fs::set_permissions(&bridge.stage_parent, std::fs::Permissions::from_mode(0o777))
            .unwrap();
        assert!(
            StageLifecycle::reserve(&bridge, &cancel, Instant::now() + Duration::from_secs(2))
                .await
                .is_err()
        );
        std::fs::set_permissions(&bridge.stage_parent, std::fs::Permissions::from_mode(0o700))
            .unwrap();
        let lifecycle =
            StageLifecycle::reserve(&bridge, &cancel, Instant::now() + Duration::from_secs(2))
                .await
                .unwrap();
        drop(lifecycle);
        assert_eq!(std::fs::read_dir(&bridge.stage_parent).unwrap().count(), 0);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn classified_failures_preserve_exact_capacity() {
        let (mut bridge, root) = fixture_bridge("");
        let cancel = tokio_util::sync::CancellationToken::new();
        let deadline = || Instant::now() + Duration::from_secs(3);
        bridge.stage_failure = Some(false);
        assert!(
            StageLifecycle::reserve(&bridge, &cancel, deadline())
                .await
                .is_err()
        );
        assert!(
            StageLifecycle::reserve(&bridge, &cancel, Instant::now())
                .await
                .is_err()
        );
        cancel.cancel();
        assert!(
            StageLifecycle::reserve(&bridge, &cancel, deadline())
                .await
                .is_err()
        );
        let cancel = tokio_util::sync::CancellationToken::new();
        bridge.stage_failure = None;
        let mut expired = StageLifecycle::reserve(&bridge, &cancel, deadline())
            .await
            .unwrap();
        assert!(expired.mark_launching(&cancel, Instant::now()).is_err());
        drop(expired);
        let mut cancelled = StageLifecycle::reserve(&bridge, &cancel, deadline())
            .await
            .unwrap();
        let ready_cancel = tokio_util::sync::CancellationToken::new();
        ready_cancel.cancel();
        assert!(cancelled.mark_launching(&ready_cancel, deadline()).is_err());
        drop(cancelled);
        let mut leases = Vec::new();
        for _ in 0..8 {
            leases.push(
                StageLifecycle::reserve(&bridge, &cancel, deadline())
                    .await
                    .unwrap(),
            );
        }
        for lease in leases {
            retire_stage(lease, deadline()).await.unwrap();
        }
        bridge.stage_failure = Some(true);
        assert!(
            StageLifecycle::reserve(&bridge, &cancel, deadline())
                .await
                .is_err()
        );
        bridge.stage_failure = None;
        let mut leases = Vec::new();
        for _ in 0..7 {
            leases.push(
                StageLifecycle::reserve(&bridge, &cancel, deadline())
                    .await
                    .unwrap(),
            );
        }
        assert!(
            StageLifecycle::reserve(
                &bridge,
                &cancel,
                Instant::now() + Duration::from_millis(100)
            )
            .await
            .is_err()
        );
        for lease in leases {
            retire_stage(lease, deadline()).await.unwrap();
        }
        let again = StageLifecycle::reserve(&bridge, &cancel, deadline())
            .await
            .unwrap();
        retire_stage(again, deadline()).await.unwrap();
        std::fs::remove_dir_all(root).unwrap();
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn dropped_render_keeps_durable_stage_charge() {
        let (bridge, root) =
            fixture_bridge("import sys,time\nsys.stdin.readline()\ntime.sleep(10)\n");
        let cancel = tokio_util::sync::CancellationToken::new();
        let mut mediator = Mediator::new(&FakeFetch, &[], None, Duration::from_secs(5), &cancel);
        let mut render = bridge.render("https://example.test/", Duration::ZERO, 100, &mut mediator);
        tokio::select! {
            _ = &mut render => panic!("render finished before drop"),
            () = tokio::time::sleep(Duration::from_millis(200)) => {}
        }
        drop(render);
        assert_eq!(std::fs::read_dir(&bridge.stage_parent).unwrap().count(), 1);
        let healthy =
            StageLifecycle::reserve(&bridge, &cancel, Instant::now() + Duration::from_secs(2))
                .await
                .unwrap();
        retire_stage(healthy, Instant::now() + Duration::from_secs(2))
            .await
            .unwrap();
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn framed_output_is_bounded_and_requires_newline() {
        let mut valid = tokio::io::BufReader::new(&b"{\"result\":\"ok\"}\n"[..]);
        let bytes = read_frame(&mut valid).await.unwrap();
        assert!(
            matches!(serde_json::from_slice::<Frame>(&bytes), Ok(Frame::Result { result }) if result == "ok")
        );
        let large = vec![b'x'; MAX_FRAME + 1];
        let mut oversized = tokio::io::BufReader::new(large.as_slice());
        assert!(read_frame(&mut oversized).await.is_err());
        let mut truncated = tokio::io::BufReader::new(&b"{\"result\":\"ok\"}"[..]);
        assert!(read_frame(&mut truncated).await.is_err());
    }
    #[cfg(unix)]
    struct FakeFetch;
    #[cfg(unix)]
    impl GuardedFetch for FakeFetch {
        fn fetch<'a>(
            &'a self,
            _: &'a str,
            _: &'a crate::transport::FetchOptions<'a>,
            _: &'a tokio_util::sync::CancellationToken,
            budget: &'a mut crate::transport::FetchBudget,
        ) -> Pin<
            Box<
                dyn Future<
                        Output = Result<
                            crate::transport::FetchResponse,
                            crate::transport::FetchError,
                        >,
                    > + Send
                    + 'a,
            >,
        > {
            Box::pin(async move {
                budget.requests_remaining -= 1;
                budget.bytes_remaining -= 4;
                let mut headers = hyper::HeaderMap::new();
                headers.insert(hyper::header::SET_COOKIE, "private=value".parse().unwrap());
                Ok(crate::transport::FetchResponse {
                    status: 200,
                    url: "https://example.test/#section".into(),
                    headers,
                    body: b"safe".to_vec(),
                })
            })
        }
    }
    #[cfg(unix)]
    fn fixture_bridge(script: &'static str) -> (ConfinedBrowserBridge, PathBuf) {
        use std::{
            os::unix::fs::DirBuilderExt,
            sync::atomic::{AtomicU64, Ordering},
        };
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let root = std::env::temp_dir().join(format!(
            "noko-bridge-test-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::DirBuilder::new()
            .mode(0o700)
            .create(&root)
            .unwrap();
        std::fs::create_dir(root.join("stages")).unwrap();
        std::fs::create_dir(root.join("app")).unwrap();
        let bridge = ConfinedBrowserBridge {
            python: PathBuf::from("/usr/bin/python3"),
            dependency_roots: vec![],
            chromium_cache: root.clone(),
            stage_parent: root.join("stages"),
            app_root: root.join("app"),
            owner_home: root.clone(),
            fixture: Some(script),
            stage_failure: None,
        };
        (bridge, root)
    }
    #[cfg(unix)]
    #[tokio::test]
    async fn concrete_bridge_mediates_fixture_and_cleans_stage() {
        let script = "import json,sys,base64\nconfig=json.loads(sys.stdin.readline())\nprint(json.dumps({'url':config['url'].split('#')[0],'method':'GET','resource_type':'document','main_navigation':True}),flush=True)\nr=json.loads(sys.stdin.readline())\nassert r['ok'] and 'set-cookie' not in r['headers']\nprint(json.dumps({'result':base64.b64decode(r['body']).decode()}),flush=True)\n";
        let (bridge, root) = fixture_bridge(script);
        let cancel = tokio_util::sync::CancellationToken::new();
        let fetch = FakeFetch;
        let mut mediator = Mediator::new(&fetch, &[], None, Duration::from_secs(5), &cancel);
        let result = bridge
            .render("https://example.test/", Duration::ZERO, 100, &mut mediator)
            .await
            .unwrap();
        assert_eq!(result, "safe");
        assert_eq!(std::fs::read_dir(&bridge.stage_parent).unwrap().count(), 0);
        std::fs::remove_dir_all(root).unwrap();
    }
    #[cfg(unix)]
    #[tokio::test]
    async fn initial_response_is_reserved_for_exact_main_frame_without_fragment() {
        let script = "import json,sys\nc=json.loads(sys.stdin.readline())\nu=c['url'].split('#')[0]\nassert c['url'].endswith('#section')\nfor main in (False, True, True):\n print(json.dumps({'url':u,'method':'GET','resource_type':'document','main_navigation':main}),flush=True)\n assert json.loads(sys.stdin.readline())['ok']\nprint(json.dumps({'result':'ok'}),flush=True)\n";
        let (bridge, root) = fixture_bridge(script);
        let cancel = tokio_util::sync::CancellationToken::new();
        let mut mediator = Mediator::new(&FakeFetch, &[], None, Duration::from_secs(5), &cancel);
        assert_eq!(
            bridge
                .render("https://example.test/", Duration::ZERO, 100, &mut mediator)
                .await
                .unwrap(),
            "ok"
        );
        assert_eq!(
            mediator.budget.requests_remaining,
            super::super::MAX_REQUESTS - 3
        );
        std::fs::remove_dir_all(root).unwrap();
    }
    #[cfg(unix)]
    #[tokio::test]
    async fn cancellation_retains_stage_without_verified_browser_close() {
        let (bridge, root) =
            fixture_bridge("import sys,time\nsys.stdin.readline()\ntime.sleep(10)\n");
        let cancel = tokio_util::sync::CancellationToken::new();
        let fetch = FakeFetch;
        let mut mediator = Mediator::new(&fetch, &[], None, Duration::from_secs(5), &cancel);
        let cancellation = async {
            tokio::time::sleep(Duration::from_millis(100)).await;
            cancel.cancel();
        };
        let (result, ()) = tokio::join!(
            bridge.render("https://example.test/", Duration::ZERO, 100, &mut mediator),
            cancellation
        );
        assert!(result.is_err());
        assert_eq!(std::fs::read_dir(&bridge.stage_parent).unwrap().count(), 1);
        // This test fixture starts only one Python process, without Chromium descendants.
        std::fs::remove_dir_all(root).unwrap();
    }
    #[cfg(unix)]
    #[tokio::test]
    async fn terminal_frame_requires_natural_success_and_eof() {
        for script in [
            "import sys\nsys.stdin.readline()\nprint('{\"result\":\"premature\"}')\nsys.exit(1)\n",
            "import sys\nsys.stdin.readline()\nprint('{\"result\":\"premature\"}')\nprint('trailing output')\n",
            "import sys,time\nsys.stdin.readline()\nprint('{\"result\":\"premature\"}')\ntime.sleep(10)\n",
        ] {
            let (bridge, root) = fixture_bridge(script);
            let cancel = tokio_util::sync::CancellationToken::new();
            let mut mediator =
                Mediator::new(&FakeFetch, &[], None, Duration::from_secs(5), &cancel);
            let result = bridge
                .render("https://example.test/", Duration::ZERO, 100, &mut mediator)
                .await;
            assert_eq!(result, Err(BrowserError::Failed));
            assert_eq!(std::fs::read_dir(&bridge.stage_parent).unwrap().count(), 1);
            std::fs::remove_dir_all(root).unwrap();
        }
    }
    #[cfg(unix)]
    #[tokio::test]
    async fn failed_launch_cleans_stage_and_fails_closed() {
        let (mut bridge, root) = fixture_bridge("");
        bridge.fixture = None;
        bridge.python = root.join("missing-python");
        let cancel = tokio_util::sync::CancellationToken::new();
        let fetch = FakeFetch;
        let mut mediator = Mediator::new(&fetch, &[], None, Duration::from_secs(5), &cancel);
        assert!(
            bridge
                .render("https://example.test/", Duration::ZERO, 100, &mut mediator)
                .await
                .is_err()
        );
        assert_eq!(std::fs::read_dir(&bridge.stage_parent).unwrap().count(), 0);
        std::fs::remove_dir_all(root).unwrap();
    }
}
