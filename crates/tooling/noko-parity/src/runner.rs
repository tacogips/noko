//! Foreground child-process execution for parity cases.
mod background;
mod files;
mod http;
use http::{HttpContext, http_step, stream_step};
mod port;
mod redact;
mod retry;
mod stream;
use crate::{
    CaseEvidence, Netguard, ParityCase, ParityError, PinnedProduct, Step, StepEvidence,
    sandbox::{self, IsolatedHome, canary::HomeCanary},
};
use files::{checked_path, git_inspect, git_setup, hash, snapshot};
use std::{
    collections::BTreeMap,
    fs,
    io::{self, Read},
    net::SocketAddr,
    path::{Component, Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

const OUTPUT_CAP: usize = 1024 * 1024;

/// Runner configuration. A run directory contains one directory per product and case.
#[derive(Debug, Clone)]
pub struct ChildProductRunner {
    pub run_dir: PathBuf,
    pub keep_home: bool,
    /// Reference step indices whose timeout is explicitly expected.
    pub expected_reference_timeouts: Vec<usize>,
    /// Home directory to check for unintended writes, explicitly supplied by caller.
    pub real_home: Option<PathBuf>,
}
impl ChildProductRunner {
    /// Construct a runner rooted at an explicit run directory.
    pub fn new(run_dir: impl Into<PathBuf>) -> Self {
        Self {
            run_dir: run_dir.into(),
            keep_home: false,
            expected_reference_timeouts: Vec::new(),
            real_home: None,
        }
    }
}
fn safe_component(value: &str) -> Result<&str, ParityError> {
    let mut parts = Path::new(value).components();
    if matches!(parts.next(), Some(Component::Normal(_))) && parts.next().is_none() {
        Ok(value)
    } else {
        Err(ParityError::Invalid(
            "invalid evidence path component".into(),
        ))
    }
}
fn empty_step() -> StepEvidence {
    StepEvidence {
        background_handle: None,
        exit: None,
        exit_class: None,
        stdout: String::new(),
        stderr: String::new(),
        events: Vec::new(),
        api_responses: Vec::new(),
        fs_snapshot: serde_json::json!({}),
        mock_trace: Vec::new(),
        mock_trace_delta: Vec::new(),
        exec_log: Vec::new(),
        egress_log: Vec::new(),
        egress_delta: Vec::new(),
    }
}

struct Recorder {
    inner: crate::mocks::egress_recorder::EgressRecorder,
    log: PathBuf,
}
impl Recorder {
    fn new(path: PathBuf) -> io::Result<Self> {
        Ok(Self {
            inner: crate::mocks::egress_recorder::EgressRecorder::start(&path)?,
            log: path,
        })
    }
    fn addr(&self) -> SocketAddr {
        self.inner.address()
    }
    fn entries(&self) -> io::Result<Vec<serde_json::Value>> {
        read_jsonl(&self.log)
    }
}

fn read_jsonl(path: &Path) -> io::Result<Vec<serde_json::Value>> {
    let content = match fs::read_to_string(path) {
        Ok(content) => content,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error),
    };
    content
        .lines()
        .map(|line| serde_json::from_str(line).map_err(io::Error::other))
        .collect()
}
fn check_deadline(deadline: Instant) -> Result<(), ParityError> {
    if Instant::now() >= deadline {
        Err(ParityError::Invalid("step timed out".into()))
    } else {
        Ok(())
    }
}
fn send_signal(id: u32, signal: &str, timeout: Duration) -> Result<(), ParityError> {
    let deadline = Instant::now() + timeout;
    check_deadline(deadline)?;
    let mut child = Command::new("/bin/kill")
        .args([format!("-{signal}"), "--".into(), format!("-{id}")])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()?;
    loop {
        if let Some(status) = child.try_wait()? {
            return if status.success() {
                Ok(())
            } else {
                Err(ParityError::Invalid("signal delivery failed".into()))
            };
        }
        if let Err(error) = check_deadline(deadline) {
            let _ = child.kill();
            let _ = child.wait();
            return Err(error);
        }
        thread::sleep(Duration::from_millis(1));
    }
}

struct Running {
    child: Child,
    group_killed: bool,
    stdout: Option<JoinHandle<io::Result<Vec<u8>>>>,
    stderr: Option<JoinHandle<io::Result<Vec<u8>>>>,
    stream_events: Arc<AtomicUsize>,
}
fn capture<R: Read + Send + 'static>(
    mut reader: R,
    progress: Option<Arc<AtomicUsize>>,
) -> JoinHandle<io::Result<Vec<u8>>> {
    thread::spawn(move || {
        let mut kept = Vec::new();
        let mut b = [0u8; 8192];
        let mut scanned = 0;
        let mut sse_data = false;
        let mut count = 0;
        loop {
            let n = reader.read(&mut b)?;
            if n == 0 {
                break;
            }
            let remain = OUTPUT_CAP.saturating_sub(kept.len());
            kept.extend_from_slice(&b[..n.min(remain)]);
            if let Some(progress) = &progress {
                while let Some(offset) = kept[scanned..].iter().position(|byte| *byte == b'\n') {
                    let end = scanned + offset;
                    let line = String::from_utf8_lossy(&kept[scanned..end]);
                    let line = line.trim_end_matches('\r');
                    if line.is_empty() && sse_data {
                        count += 1;
                        sse_data = false;
                    } else if line.starts_with("data:") {
                        sse_data = true;
                    } else if serde_json::from_str::<serde_json::Value>(line).is_ok() {
                        count += 1;
                    }
                    scanned = end + 1;
                }
                progress.store(count, Ordering::Release);
            }
        }
        Ok(kept)
    })
}
fn kill_group(id: u32, signal: &str) {
    let _ = Command::new("/bin/kill")
        .args([format!("-{signal}"), "--".into(), format!("-{id}")])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
}
impl Running {
    fn start(
        program: &Path,
        args: &[String],
        guard: &Netguard,
        home: &IsolatedHome,
        proxy: SocketAddr,
        tokens: &crate::fixture::Tokens,
        env: &BTreeMap<String, String>,
    ) -> Result<Self, ParityError> {
        // The child runs in an isolated project directory, so resolve the
        // executable against the caller's working directory before changing cwd.
        let program = program.canonicalize().map_err(|error| {
            io::Error::new(
                error.kind(),
                format!("resolve executable {}: {error}", program.display()),
            )
        })?;
        let mut cmd = sandbox::command(&program, guard)?;
        cmd.args(
            args.iter()
                .map(|arg| tokens.expand(arg))
                .collect::<Result<Vec<_>, _>>()?,
        );
        sandbox::env::configure(&mut cmd, home, proxy);
        for (key, value) in env {
            cmd.env(key, tokens.expand(value)?);
        }
        #[cfg(unix)]
        {
            use std::os::unix::process::CommandExt;
            cmd.process_group(0);
        }
        tokens.release_ports();
        let mut child = cmd
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|error| {
                io::Error::new(
                    error.kind(),
                    format!(
                        "spawn executable {} in {}: {error}",
                        program.display(),
                        home.path("project").display()
                    ),
                )
            })?;
        let stream_events = Arc::new(AtomicUsize::new(0));
        let stdout = capture(
            child
                .stdout
                .take()
                .ok_or_else(|| io::Error::other("stdout unavailable"))?,
            Some(Arc::clone(&stream_events)),
        );
        let stderr = capture(
            child
                .stderr
                .take()
                .ok_or_else(|| io::Error::other("stderr unavailable"))?,
            None,
        );
        Ok(Self {
            child,
            group_killed: false,
            stdout: Some(stdout),
            stderr: Some(stderr),
            stream_events,
        })
    }
    fn finish(mut self, timeout: Duration) -> Result<StepEvidence, ParityError> {
        let deadline = Instant::now() + timeout;
        let mut timed_out = false;
        let status = loop {
            if let Some(status) = self.child.try_wait()? {
                break status;
            }
            if Instant::now() >= deadline {
                self.kill_group_once();
                self.child.kill().ok();
                timed_out = true;
                break self.child.wait()?;
            }
            thread::sleep(Duration::from_millis(10));
        };
        self.kill_group_once();
        let out = self
            .stdout
            .take()
            .ok_or_else(|| io::Error::other("stdout unavailable"))?
            .join()
            .map_err(|_| io::Error::other("stdout reader panicked"))??;
        let err = self
            .stderr
            .take()
            .ok_or_else(|| io::Error::other("stderr unavailable"))?
            .join()
            .map_err(|_| io::Error::other("stderr reader panicked"))??;
        let mut e = empty_step();
        e.exit = status.code();
        e.exit_class = Some(
            match e.exit {
                _ if timed_out => "timeout",
                Some(0) => "success",
                Some(2) => "usage",
                Some(_) => "failure",
                None => "signaled",
            }
            .into(),
        );
        e.stdout = String::from_utf8_lossy(&out).into_owned();
        e.stderr = String::from_utf8_lossy(&err).into_owned();
        e.events = e
            .stdout
            .lines()
            .filter_map(|l| serde_json::from_str(l).ok())
            .collect();
        Ok(e)
    }

    fn finish_stream(
        mut self,
        timeout: Duration,
        max_events: Option<usize>,
    ) -> Result<(StepEvidence, bool), ParityError> {
        let deadline = Instant::now() + timeout;
        let mut reached = false;
        loop {
            if max_events.is_some_and(|limit| self.stream_events.load(Ordering::Acquire) >= limit) {
                reached = true;
                self.kill_group_once();
                break;
            }
            if self.child.try_wait()?.is_some() || Instant::now() >= deadline {
                break;
            }
            thread::sleep(Duration::from_millis(5));
        }
        let remaining = deadline
            .saturating_duration_since(Instant::now())
            .max(Duration::from_millis(1000));
        Ok((self.finish(remaining)?, reached))
    }
    fn kill_group_once(&mut self) {
        if !self.group_killed {
            kill_group(self.child.id(), "KILL");
            self.group_killed = true;
        }
    }
}
impl Drop for Running {
    fn drop(&mut self) {
        self.kill_group_once();
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Some(stdout) = self.stdout.take() {
            let _ = stdout.join();
        }
        if let Some(stderr) = self.stderr.take() {
            let _ = stderr.join();
        }
    }
}
impl ChildProductRunner {
    fn run_once(
        &self,
        target: &PinnedProduct,
        case: &ParityCase,
    ) -> Result<CaseEvidence, ParityError> {
        safe_component(&target.name)?;
        safe_component(&case.id.0)?;
        sandbox::admit(case)?;
        let guard = sandbox::guard_for(&target.name, &case.netguard);
        let real_home = self
            .real_home
            .as_ref()
            .ok_or_else(|| ParityError::Invalid("real HOME unavailable for canary".into()))?;
        let canary = HomeCanary::capture(real_home)?;
        #[cfg(target_os = "macos")]
        let home = if crate::fixture::needs_native_engine(case, &target.name) {
            IsolatedHome::new_trusted(self.keep_home)?
        } else {
            IsolatedHome::new(self.keep_home)?
        };
        #[cfg(not(target_os = "macos"))]
        let home = IsolatedHome::new(self.keep_home)?;
        let recorder = Recorder::new(home.path("logs/egress.jsonl"))?;
        let mocks = crate::mocks::declared::DeclaredMocks::start(
            &case.http_mocks,
            &home.path("logs/mock.jsonl"),
        )?;
        let tokens = crate::fixture::Tokens::new(case, &home, mocks.urls(), &target.name)?;
        let http_context = HttpContext {
            guard: &guard,
            home: &home,
            proxy: recorder.addr(),
            tokens: &tokens,
            env: &case.env,
        };
        let mut evidence = CaseEvidence {
            case_id: case.id.clone(),
            product: target.name.clone(),
            binary_sha256: hash(
                &target.binary_path,
                Instant::now() + Duration::from_secs(30),
            )?,
            steps: Vec::new(),
        };
        let mut daemon: Option<Running> = None;
        let mut children = BTreeMap::<String, Running>::new();
        let mut daemon_args = None;
        let mut csrf_tokens = Vec::new();
        let result = (|| -> Result<(), ParityError> {
            for (step_index, original_step) in case.steps.iter().enumerate() {
                let (mut step, options) = match original_step {
                    Step::Configured { step, options } => ((**step).clone(), Some(options)),
                    _ => (original_step.clone(), None),
                };
                if let Some(options) = options {
                    let args_override = if target.name == "noko" {
                        &options.args_noko
                    } else {
                        &options.args_riela
                    };
                    let env_override = if target.name == "noko" {
                        &options.env_noko
                    } else {
                        &options.env_riela
                    };
                    match &mut step {
                        Step::Cli { args, env, .. }
                        | Step::Executable { args, env, .. }
                        | Step::CliStart { args, env, .. }
                        | Step::BoundedRun { args, env, .. }
                        | Step::DaemonStart { args, env, .. } => {
                            if let Some(value) = args_override {
                                *args = value.clone();
                            }
                            if let Some(value) = env_override {
                                env.extend(value.clone());
                            }
                        }
                        _ if args_override.is_some() || env_override.is_some() => {
                            return Err(ParityError::Invalid(
                                "product overrides require a CLI step".into(),
                            ));
                        }
                        _ => {}
                    }
                }
                let mut e = empty_step();
                match &step {
                    Step::Configured { .. } => {
                        return Err(ParityError::Invalid("nested configured step".into()));
                    }
                    Step::Cli {
                        args,
                        timeout_ms,
                        env,
                    } => {
                        let mut step_env = case.env.clone();
                        step_env.extend(env.clone());
                        e = Running::start(
                            &target.binary_path,
                            args,
                            &guard,
                            &home,
                            recorder.addr(),
                            &tokens,
                            &step_env,
                        )?
                        .finish(Duration::from_millis(*timeout_ms))?;
                    }
                    Step::Executable {
                        program,
                        args,
                        timeout_ms,
                        env,
                    } => {
                        let mut step_env = case.env.clone();
                        step_env.extend(env.clone());
                        let program = tokens.expand(program)?;
                        e = Running::start(
                            Path::new(&program),
                            args,
                            &guard,
                            &home,
                            recorder.addr(),
                            &tokens,
                            &step_env,
                        )?
                        .finish(Duration::from_millis(*timeout_ms))?;
                    }
                    Step::GitSetup {
                        timeout_ms,
                        checkout_untracked,
                    } => {
                        e = git_setup(
                            &home,
                            &guard,
                            recorder.addr(),
                            &tokens,
                            &case.env,
                            *timeout_ms,
                            *checkout_untracked,
                        )?;
                    }
                    Step::GitInspect { timeout_ms } => {
                        e = git_inspect(
                            &home,
                            &guard,
                            recorder.addr(),
                            &tokens,
                            &case.env,
                            *timeout_ms,
                        )?;
                    }
                    Step::CliStart { handle, args, env } => {
                        if handle.is_empty() || children.contains_key(handle) {
                            return Err(ParityError::Invalid(
                                "invalid or duplicate CLI handle".into(),
                            ));
                        }
                        let mut step_env = case.env.clone();
                        step_env.extend(env.clone());
                        let child = Running::start(
                            &target.binary_path,
                            args,
                            &guard,
                            &home,
                            recorder.addr(),
                            &tokens,
                            &step_env,
                        )?;
                        children.insert(handle.clone(), child);
                    }
                    Step::CliSignal {
                        handle,
                        signal,
                        timeout_ms,
                        ready_file,
                    } => {
                        if !["TERM", "INT", "HUP", "KILL"].contains(&signal.as_str()) {
                            return Err(ParityError::Invalid("invalid signal".into()));
                        }
                        let child = children
                            .get_mut(handle)
                            .ok_or_else(|| ParityError::Invalid("unknown CLI handle".into()))?;
                        if ready_file.is_some() {
                            port::wait_ready(
                                child,
                                &home,
                                ready_file,
                                None,
                                Duration::from_millis(*timeout_ms),
                            )?;
                        }
                        send_signal(child.child.id(), signal, Duration::from_millis(*timeout_ms))?;
                    }
                    Step::CliWait { handle, timeout_ms } => {
                        let child = children
                            .remove(handle)
                            .ok_or_else(|| ParityError::Invalid("unknown CLI handle".into()))?;
                        e = child.finish(Duration::from_millis(*timeout_ms))?;
                    }
                    Step::BoundedRun {
                        args,
                        env,
                        duration_ms,
                        signal,
                        timeout_ms,
                    } => {
                        if !["TERM", "INT", "HUP", "KILL"].contains(&signal.as_str()) {
                            return Err(ParityError::Invalid("invalid signal".into()));
                        }
                        let mut step_env = case.env.clone();
                        step_env.extend(env.clone());
                        let mut running = Running::start(
                            &target.binary_path,
                            args,
                            &guard,
                            &home,
                            recorder.addr(),
                            &tokens,
                            &step_env,
                        )?;
                        let deadline = Instant::now() + Duration::from_millis(*duration_ms);
                        while Instant::now() < deadline {
                            if running.child.try_wait()?.is_some() {
                                let failure = running.finish(Duration::from_millis(1000))?;
                                let message = format!(
                                    "bounded command exited before signal: exit={:?}, stderr={}",
                                    failure.exit, failure.stderr
                                );
                                background::record_failure(
                                    failure,
                                    &home,
                                    &recorder,
                                    &tokens,
                                    &mut evidence.steps,
                                )?;
                                return Err(ParityError::Invalid(message));
                            }
                            thread::sleep(
                                Duration::from_millis(5)
                                    .min(deadline.saturating_duration_since(Instant::now())),
                            );
                        }
                        send_signal(
                            running.child.id(),
                            signal,
                            Duration::from_millis(*timeout_ms),
                        )?;
                        e = running.finish(Duration::from_millis(*timeout_ms))?;
                        e.exit_class = Some("bounded-run".into());
                    }
                    Step::DaemonStart {
                        args,
                        env,
                        timeout_ms,
                        ready_file,
                        port,
                        ready_port,
                    } => {
                        if daemon.is_some() {
                            return Err(ParityError::Invalid("daemon already running".into()));
                        }
                        let port = match (port, ready_port) {
                            (Some(_), Some(_)) => {
                                return Err(ParityError::Invalid(
                                    "specify only one daemon readiness port".into(),
                                ));
                            }
                            (Some(port), None) => Some(*port),
                            (None, Some(value)) => {
                                Some(tokens.expand(value)?.parse::<u16>().map_err(|_| {
                                    ParityError::Invalid("invalid daemon readiness port".into())
                                })?)
                            }
                            (None, None) => None,
                        };
                        let mut step_env = case.env.clone();
                        step_env.extend(env.clone());
                        let mut running = Running::start(
                            &target.binary_path,
                            args,
                            &guard,
                            &home,
                            recorder.addr(),
                            &tokens,
                            &step_env,
                        )?;
                        if let Err(error) = port::wait_ready(
                            &mut running,
                            &home,
                            ready_file,
                            port,
                            Duration::from_millis(*timeout_ms),
                        ) {
                            let failure = running.finish(Duration::from_millis(100))?;
                            let message = format!(
                                "{error}: exit={:?}, stderr={}",
                                failure.exit, failure.stderr
                            );
                            background::record_failure(
                                failure,
                                &home,
                                &recorder,
                                &tokens,
                                &mut evidence.steps,
                            )?;
                            if ready_port.as_ref().is_some_and(|p| p.contains("${port:"))
                                && matches!(error, ParityError::Invalid(ref text) if text == "daemon exited before ready")
                            {
                                return Err(ParityError::DaemonStartRetry(message));
                            }
                            return Err(ParityError::Invalid(message));
                        }
                        daemon_args = Some((args.clone(), ready_file.clone(), port, step_env));
                        daemon = Some(running);
                    }
                    Step::Signal { signal, timeout_ms } => {
                        let running = daemon
                            .as_mut()
                            .ok_or_else(|| ParityError::Invalid("no daemon".into()))?;
                        if !["TERM", "INT", "HUP", "KILL"].contains(&signal.as_str()) {
                            return Err(ParityError::Invalid("invalid signal".into()));
                        }
                        send_signal(
                            running.child.id(),
                            signal,
                            Duration::from_millis(*timeout_ms),
                        )?;
                    }
                    Step::Restart { timeout_ms } => {
                        if let Some(old) = daemon.take() {
                            drop(old);
                        }
                        let (args, file, port, step_env) = daemon_args
                            .as_ref()
                            .ok_or_else(|| ParityError::Invalid("no daemon to restart".into()))?;
                        if let Some(file) = file {
                            let path = checked_path(&home.path("project"), file)?;
                            if path.exists() {
                                fs::remove_file(path)?;
                            }
                        }
                        let mut running = Running::start(
                            &target.binary_path,
                            args,
                            &guard,
                            &home,
                            recorder.addr(),
                            &tokens,
                            step_env,
                        )?;
                        port::wait_ready(
                            &mut running,
                            &home,
                            file,
                            *port,
                            Duration::from_millis(*timeout_ms),
                        )?;
                        daemon = Some(running);
                    }
                    Step::Wait { timeout_ms } => {
                        let running = daemon
                            .take()
                            .ok_or_else(|| ParityError::Invalid("no daemon".into()))?;
                        e = running.finish(Duration::from_millis(*timeout_ms))?;
                    }
                    Step::FsSnapshot {
                        root,
                        paths,
                        exclude,
                        timeout_ms,
                    } => {
                        let root = match root {
                            Some(root) => PathBuf::from(tokens.expand(root)?),
                            None => home.path("project"),
                        };
                        let root = if root.is_relative() {
                            home.path("project").join(root)
                        } else {
                            root
                        };
                        let root = root.canonicalize()?;
                        if !root.starts_with(home.root().canonicalize()?) {
                            return Err(ParityError::Invalid(
                                "snapshot root escapes case directory".into(),
                            ));
                        }
                        e.fs_snapshot = snapshot(
                            &root,
                            paths,
                            exclude,
                            Instant::now() + Duration::from_millis(*timeout_ms),
                            &|text| tokens.normalize_for_step(text, step_index),
                        )?;
                    }
                    Step::Http {
                        method,
                        url,
                        body,
                        headers,
                        timeout_ms,
                    } => {
                        e = http_step(
                            url,
                            method,
                            body.as_deref(),
                            headers,
                            *timeout_ms,
                            &http_context,
                        )?;
                    }
                    Step::HttpStream {
                        url,
                        headers,
                        timeout_ms,
                        max_events,
                    } => {
                        e = stream_step(url, headers, *timeout_ms, *max_events, &http_context)?;
                    }
                    Step::Shutdown {
                        signal,
                        timeout_ms,
                        port,
                    } => {
                        let deadline = Instant::now() + Duration::from_millis(*timeout_ms);
                        if !["TERM", "INT", "HUP"].contains(&signal.as_str()) {
                            return Err(ParityError::Invalid("invalid shutdown signal".into()));
                        }
                        let running = daemon
                            .take()
                            .ok_or_else(|| ParityError::Invalid("no daemon".into()))?;
                        send_signal(
                            running.child.id(),
                            signal,
                            deadline.saturating_duration_since(Instant::now()),
                        )?;
                        e = running.finish(deadline.saturating_duration_since(Instant::now()))?;
                        if let Some(port) = port {
                            let port = tokens.expand(port)?.parse::<u16>().map_err(|_| {
                                ParityError::Invalid("invalid shutdown port".into())
                            })?;
                            port::wait_released(port, deadline)?;
                        }
                    }
                    Step::GraphQl {
                        url,
                        query,
                        timeout_ms,
                    } => {
                        let body = serde_json::json!({"query":query}).to_string();
                        e = http_step(
                            url,
                            "POST",
                            Some(&body),
                            &BTreeMap::new(),
                            *timeout_ms,
                            &http_context,
                        )?;
                    }
                }
                for response in &e.api_responses {
                    if let Some(secret) = response
                        .pointer("/body/csrfToken")
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                    {
                        csrf_tokens.push(secret.to_owned());
                    }
                }
                tokens.add_output(options.and_then(|o| o.name.clone()), e.stdout.clone());
                if let Some(body) = e.api_responses.iter().find_map(|response| {
                    response
                        .pointer("/body/csrfToken")
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                        .and_then(|_| response.get("body"))
                }) {
                    let mut sanitized = body.clone();
                    redact::value(&mut sanitized, &csrf_tokens);
                    let status = e
                        .stdout
                        .rsplit_once('\n')
                        .map(|(_, status)| status)
                        .unwrap_or("");
                    e.stdout = format!("{}\n{}", serde_json::to_string(&sanitized)?, status);
                }
                e.stdout = tokens.normalize(&e.stdout);
                e.stderr = tokens.normalize(&e.stderr);
                e.mock_trace = read_jsonl(&home.path("logs/mock.jsonl"))?;
                e.exec_log = read_jsonl(&home.path("logs/exec.jsonl"))?;
                e.egress_log = recorder.entries()?;
                if e.egress_log.iter().any(|entry| {
                    entry.get("allowed").and_then(serde_json::Value::as_bool) != Some(true)
                }) {
                    return Err(ParityError::Invalid(
                        "egress proxy recorded a prohibited attempt".into(),
                    ));
                }
                for value in e
                    .events
                    .iter_mut()
                    .chain(e.api_responses.iter_mut())
                    .chain(e.mock_trace.iter_mut())
                    .chain(e.exec_log.iter_mut())
                    .chain(e.egress_log.iter_mut())
                {
                    tokens.normalize_value(value);
                }
                let previous = evidence.steps.last();
                let mock_start = previous.map_or(0, |step| step.mock_trace.len());
                let egress_start = previous.map_or(0, |step| step.egress_log.len());
                e.mock_trace_delta = e.mock_trace.iter().skip(mock_start).cloned().collect();
                e.egress_delta = e.egress_log.iter().skip(egress_start).cloned().collect();
                // Snapshot hashes are opaque data, never normalize them.
                let timed_out = e.exit_class.as_deref() == Some("timeout");
                evidence.steps.push(e);
                if timed_out
                    && !(target.name == "riela"
                        && self.expected_reference_timeouts.contains(&step_index))
                {
                    return Err(ParityError::Invalid("step timed out".into()));
                }
            }
            Ok(())
        })();
        for (index, step) in evidence.steps.iter_mut().enumerate() {
            step.stdout = tokens.normalize_for_step(&step.stdout, index);
            step.stderr = tokens.normalize_for_step(&step.stderr, index);
            for value in step.events.iter_mut().chain(step.api_responses.iter_mut()) {
                tokens.normalize_value_for_step(value, index);
            }
        }
        let cleanup = background::finish_background(children, &tokens, &mut evidence.steps);
        let result = result.and(cleanup);
        drop(daemon);
        let Recorder { inner, log } = recorder;
        drop(inner);
        let mut final_log = read_jsonl(&log)?;
        let prohibited = final_log
            .iter()
            .any(|entry| entry.get("allowed").and_then(serde_json::Value::as_bool) != Some(true));
        for value in &mut final_log {
            tokens.normalize_value(value);
        }
        let mut final_mock = read_jsonl(&home.path("logs/mock.jsonl"))?;
        for value in &mut final_mock {
            tokens.normalize_value(value);
        }
        let previous_mock = evidence
            .steps
            .iter()
            .rev()
            .nth(1)
            .map_or(0, |step| step.mock_trace.len());
        let previous_egress = evidence
            .steps
            .iter()
            .rev()
            .nth(1)
            .map_or(0, |step| step.egress_log.len());
        if let Some(last) = evidence.steps.last_mut() {
            last.mock_trace_delta = final_mock.iter().skip(previous_mock).cloned().collect();
            last.mock_trace = final_mock;
            last.egress_log = final_log.clone();
            last.egress_delta = final_log.iter().skip(previous_egress).cloned().collect();
        }
        let clean = canary.unchanged()?;
        let final_result = if !clean {
            Err(ParityError::Invalid("real home leak canary changed".into()))
        } else if prohibited {
            Err(ParityError::Invalid(
                "egress proxy recorded a prohibited attempt".into(),
            ))
        } else {
            result
        };
        let mut evidence_value = serde_json::to_value(&evidence)?;
        redact::value(&mut evidence_value, &csrf_tokens);
        evidence = serde_json::from_value(evidence_value)?;
        for value in &mut final_log {
            redact::value(value, &csrf_tokens);
        }
        let dir = self.run_dir.join(&target.name).join(&case.id.0);
        fs::create_dir_all(&dir)?;
        fs::write(
            dir.join("egress.json"),
            serde_json::to_vec_pretty(&final_log)?,
        )?;
        fs::write(
            dir.join("evidence.json"),
            serde_json::to_vec_pretty(&evidence)?,
        )?;
        if let Err(ref error) = final_result {
            fs::write(
                dir.join("failure.json"),
                serde_json::to_vec_pretty(
                    &serde_json::json!({"error":redact::text(&error.to_string(), &csrf_tokens)}),
                )?,
            )?;
        }
        final_result.map_err(|error| redact::error(error, &csrf_tokens))?;
        Ok(evidence)
    }
}
