//! Interactive, confined implementation of the browser bridge.
use super::{
    BrowserBridge, BrowserError, BrowserPage, GuardedFetch, MAX_RESPONSE_BYTES, Mediator,
    RouteRequest, StagedBridge,
};
use base64::{Engine, engine::general_purpose::STANDARD};
use noko_procrun::{InteractiveChild, ShutdownProof};
use noko_sandbox::{
    AdmissionLease, AdmissionPool, BrowserLaunch, BrowserLaunchError, BrowserStageCreateError,
    BrowserStageParent, HostPaths, spawn_browser_bridge,
};
use serde::{Deserialize, Serialize};
use std::{future::Future, path::PathBuf, pin::Pin, time::Duration};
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
    #[cfg(all(test, not(target_os = "linux")))]
    fixture_needs_witness: bool,
}
#[derive(Serialize)]
struct Config<'a> {
    url: &'a str,
    timeout_ms: u64,
    wait_ms: u64,
    max_text_chars: usize,
    projection: bool,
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
        target_id: String,
        request_id: String,
        redirected_request_id: Option<String>,
        frame_id: String,
    },
    Result {
        result: String,
    },
    PageResult {
        page: BrowserPage,
    },
}
#[derive(Serialize)]
struct Reply {
    ok: bool,
    status: u16,
    headers: Vec<(String, String)>,
    body: String,
    target_id: String,
    request_id: String,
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
            self.render_inner(url, wait, max_text_chars, mediator, false)
                .await
                .map(|page| page.text)
        })
    }
    fn render_page<'a, F: GuardedFetch + Sync>(
        &'a self,
        url: &'a str,
        wait: Duration,
        max_text_chars: usize,
        mediator: &'a mut Mediator<'_, F>,
    ) -> Pin<Box<dyn Future<Output = Result<BrowserPage, BrowserError>> + Send + 'a>> {
        self.render_inner(url, wait, max_text_chars, mediator, true)
    }
}
impl ConfinedBrowserBridge {
    fn render_inner<'a, F: GuardedFetch + Sync>(
        &'a self,
        url: &'a str,
        wait: Duration,
        max_text_chars: usize,
        mediator: &'a mut Mediator<'_, F>,
        projection: bool,
    ) -> Pin<Box<dyn Future<Output = Result<BrowserPage, BrowserError>> + Send + 'a>> {
        Box::pin(async move {
            if url.len() > 4096 || max_text_chars == 0 || max_text_chars > 50_000 {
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
                #[cfg(all(test, not(target_os = "linux")))]
                let needs_witness = self.fixture_needs_witness;
                #[cfg(any(not(test), target_os = "linux"))]
                let needs_witness = false;
                (child, needs_witness)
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
                projection,
            };
            let cancel = mediator.cancel.clone();
            let deadline = mediator.deadline;
            let mut admitted_url: Option<String> = None;
            let mut root_identity: Option<(String, String)> = None;
            let operation = async {
                write_json(&mut running.child, &cfg).await?;
                loop {
                    let bytes = read_frame(&mut stdout).await?;
                    let frame: Frame =
                        serde_json::from_slice(&bytes).map_err(|_| BrowserError::Failed)?;
                    match frame {
                        Frame::Result { result } => {
                            if initial.is_some()
                                || mediator.failed
                                || result.chars().count() > max_text_chars
                            {
                                return Err(BrowserError::Failed);
                            }
                            if projection {
                                return Err(BrowserError::Failed);
                            }
                            return Ok(BrowserPage {
                                url: String::new(),
                                title: String::new(),
                                text: result,
                                links: Vec::new(),
                                published_at: None,
                            });
                        }
                        Frame::PageResult { page } => {
                            if !projection || initial.is_some() || mediator.failed {
                                return Err(BrowserError::Failed);
                            }
                            let actual =
                                crate::url::parse_destination(&page.url, mediator.blocked_hosts)
                                    .map_err(|_| BrowserError::Failed)?;
                            let mut network = actual.clone();
                            network.set_fragment(None);
                            if admitted_url.as_deref() != Some(network.as_str())
                                || page.url.len() > 4096
                                || page.title.chars().count() > 500
                                || page.text.chars().count() > max_text_chars
                                || page.links.len() > 200
                                || page.links.iter().any(|link| link.len() > 4096)
                                || serde_json::to_vec(&page.links)
                                    .map_or(true, |links| links.len() > 128 * 1024 + 1)
                                || page
                                    .published_at
                                    .as_ref()
                                    .is_some_and(|d| d.chars().count() > 80)
                            {
                                return Err(BrowserError::Failed);
                            }
                            return Ok(page);
                        }
                        Frame::Route {
                            url,
                            method,
                            resource_type,
                            main_navigation,
                            target_id,
                            request_id,
                            redirected_request_id,
                            frame_id,
                        } => {
                            if url.len() > 4096 || method.len() > 16 || resource_type.len() > 64 {
                                return Err(BrowserError::Failed);
                            }
                            let response = if main_navigation && initial.is_some() {
                                if target_id.is_empty()
                                    || target_id.len() > 512
                                    || request_id.is_empty()
                                    || request_id.len() > 512
                                    || frame_id.is_empty()
                                    || frame_id.len() > 512
                                    || redirected_request_id.is_some()
                                    || method != "GET"
                                    || resource_type != "document"
                                    || url != request_url.as_str()
                                {
                                    return Err(BrowserError::Failed);
                                }
                                mediator.hops.register_initial(&target_id, &request_id)?;
                                root_identity = Some((target_id.clone(), frame_id.clone()));
                                initial.take().ok_or(BrowserError::Failed)
                            } else {
                                mediator
                                    .route_hop(super::hops::HopRequest {
                                        route: RouteRequest {
                                            url: &url,
                                            method: &method,
                                            resource_type: &resource_type,
                                        },
                                        target: &target_id,
                                        id: &request_id,
                                        predecessor: redirected_request_id.as_deref(),
                                        frame: &frame_id,
                                    })
                                    .await
                            };
                            let reply = match response {
                                Ok(response) => {
                                    if main_navigation {
                                        if root_identity.as_ref()
                                            != Some(&(target_id.clone(), frame_id.clone()))
                                        {
                                            return Err(BrowserError::Failed);
                                        }
                                        let mut admitted = crate::url::parse_destination(
                                            &response.url,
                                            mediator.blocked_hosts,
                                        )
                                        .map_err(|_| BrowserError::Failed)?;
                                        admitted.set_fragment(None);
                                        admitted_url =
                                            (response.status == 200).then(|| admitted.to_string());
                                    }
                                    if response.body.len() > MAX_RESPONSE_BYTES {
                                        return Err(BrowserError::Failed);
                                    }
                                    if response.headers.contains_key(hyper::header::CONNECTION)
                                        || response
                                            .headers
                                            .contains_key(hyper::header::CONTENT_ENCODING)
                                    {
                                        return Err(BrowserError::Failed);
                                    }
                                    let mut headers = Vec::new();
                                    let mut header_bytes = 0usize;
                                    for (name, value) in &response.headers {
                                        if matches!(
                                            name.as_str(),
                                            "set-cookie"
                                                | "connection"
                                                | "keep-alive"
                                                | "proxy-authenticate"
                                                | "proxy-authorization"
                                                | "te"
                                                | "trailer"
                                                | "transfer-encoding"
                                                | "upgrade"
                                                | "content-length"
                                                | "content-encoding"
                                        ) {
                                            continue;
                                        }
                                        let value =
                                            value.to_str().map_err(|_| BrowserError::Failed)?;
                                        header_bytes = header_bytes
                                            .saturating_add(name.as_str().len() + value.len());
                                        if header_bytes > 65_536 {
                                            return Err(BrowserError::Failed);
                                        }
                                        headers.push((name.as_str().to_owned(), value.to_owned()));
                                    }
                                    Reply {
                                        ok: true,
                                        status: response.status,
                                        headers,
                                        body: STANDARD.encode(response.body),
                                        target_id,
                                        request_id,
                                    }
                                }
                                Err(BrowserError::Blocked) => Reply {
                                    ok: false,
                                    status: 0,
                                    headers: Vec::new(),
                                    body: String::new(),
                                    target_id,
                                    request_id,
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
                        // A host process exiting on other platforms does not prove
                        // that its detached browser descendants have stopped.
                        #[cfg(not(target_os = "linux"))]
                        if needs_witness {
                            return Err(BrowserError::Failed);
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
#[path = "confined_tests.rs"]
mod tests;
