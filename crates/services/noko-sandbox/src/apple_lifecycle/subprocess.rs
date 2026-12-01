//! Private launchd ownership and bounded control of the native XPC bridge.
//! This transport is not connected to the production launch gate.
use super::{AppleHelperTransport, AppleOutputCapture, capture::Drains};
use noko_flock::LockFile;
use rustix::net::{SendAncillaryBuffer, SendAncillaryMessage, SendFlags, sendmsg};
use std::fs::{self, OpenOptions};
use std::io::{self, Read, Write};
use std::mem::MaybeUninit;
use std::os::fd::AsFd;
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::fs::{FileTypeExt, MetadataExt};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{self, Receiver};
use std::thread;
use std::time::{Duration, Instant};
use tokio_util::sync::CancellationToken;

mod authority;

const BRIDGE: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/noko-apple-xpc"));
const FRAME_LIMIT: usize = 32;

/// All paths belong to a private attempt directory retained by the lifecycle owner.
/// The caller creates the runtime bundle and supplies separate guest I/O paths.
pub struct AppleSubprocessConfig {
    pub label: String,
    pub workload_id: String,
    pub domain: String,
    pub attempt_dir: PathBuf,
    pub runtime_helper: PathBuf,
    pub runtime_bundle: PathBuf,
    pub guest_stdin: PathBuf,
    pub guest_stdout: PathBuf,
    pub guest_stderr: PathBuf,
    pub timeout: Duration,
}

#[derive(Debug, thiserror::Error)]
pub enum AppleSubprocessError {
    #[error("invalid XPC transport configuration")]
    InvalidConfiguration,
    #[error("XPC transport I/O failed")]
    Io(#[from] io::Error),
    #[error("XPC transport timed out")]
    Timeout,
    #[error("XPC control or launchd operation failed")]
    Operation,
    #[error("guest output limit exceeded")]
    OutputLimit,
    #[error("guest output read failed")]
    OutputRead,
    #[error("guest execution cancelled")]
    Cancelled,
    #[error("XPC control protocol failed")]
    Protocol,
}

type Result<T> = std::result::Result<T, AppleSubprocessError>;

fn receive_error(error: mpsc::RecvTimeoutError) -> AppleSubprocessError {
    match error {
        mpsc::RecvTimeoutError::Timeout => AppleSubprocessError::Timeout,
        mpsc::RecvTimeoutError::Disconnected => AppleSubprocessError::Operation,
    }
}

fn receive_reply_until(
    replies: &Receiver<io::Result<Vec<u8>>>,
    deadline: Instant,
) -> Result<Vec<u8>> {
    Ok(replies
        .recv_timeout(deadline.saturating_duration_since(Instant::now()))
        .map_err(receive_error)??)
}

struct Bridge {
    child: Child,
    writer: mpsc::Sender<(&'static [u8], mpsc::SyncSender<io::Result<()>>)>,
    replies: Receiver<io::Result<Vec<u8>>>,
}
fn bridge(
    child: Child,
    mut input: impl Write + Send + 'static,
    output: impl Read + Send + 'static,
) -> Bridge {
    let (send, replies) = mpsc::sync_channel(1);
    thread::spawn(move || read_frames(output, send));
    let (writer, receiver) = mpsc::channel::<(&'static [u8], mpsc::SyncSender<io::Result<()>>)>();
    thread::spawn(move || {
        while let Ok((command, done)) = receiver.recv() {
            let result = input.write_all(command).and_then(|()| input.flush());
            let _ = done.send(result);
        }
    });
    Bridge {
        child,
        writer,
        replies,
    }
}
impl Drop for Bridge {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

pub struct AppleSubprocessTransport {
    config: AppleSubprocessConfig,
    plist: PathBuf,
    bridge_path: PathBuf,
    bridge: Option<Bridge>,
    pending_reply: bool,
    authority: Option<LockFile>,
    registered: bool,
    bootstrap_sent: bool,
    capture: Option<Captured>,
}

struct Captured {
    input: Option<fs::File>,
    limit: usize,
    output: AppleOutputCapture,
    cancel: CancellationToken,
    drains: Option<Drains>,
}

fn identifier(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 200
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b".-_".contains(&b))
}
fn xml(value: &str) -> String {
    value
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&apos;")
}
fn path_text(path: &Path) -> Result<&str> {
    path.to_str()
        .filter(|v| path.is_absolute() && !v.is_empty() && !v.chars().any(char::is_control))
        .ok_or(AppleSubprocessError::InvalidConfiguration)
}
fn create_private(path: &Path, bytes: &[u8], mode: u32) -> Result<()> {
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(mode)
        .open(path)?;
    file.write_all(bytes)?;
    Ok(())
}

// The helper opens this path itself. Keep it within a private, owner-controlled
// bundle and refuse existing entries rather than trusting an unbound log file.
fn bind_log_sink(bundle: &Path) -> Result<()> {
    let metadata = fs::symlink_metadata(bundle)?;
    if !metadata.is_dir()
        || metadata.uid() != noko_fsafe::current_euid()
        || metadata.mode() & 0o077 != 0
    {
        return Err(AppleSubprocessError::InvalidConfiguration);
    }
    std::os::unix::fs::symlink("/dev/null", bundle.join("stdio.log"))?;
    verify_log_sink(bundle)
}

fn verify_log_sink(bundle: &Path) -> Result<()> {
    let metadata = fs::symlink_metadata(bundle)?;
    let sink = bundle.join("stdio.log");
    if !metadata.is_dir()
        || metadata.uid() != noko_fsafe::current_euid()
        || metadata.mode() & 0o077 != 0
        || !fs::symlink_metadata(&sink)?.file_type().is_symlink()
        || fs::read_link(&sink)? != Path::new("/dev/null")
    {
        return Err(AppleSubprocessError::InvalidConfiguration);
    }
    Ok(())
}

// Drains only one small frame, closes on malformed or oversized output, and
// never prints any bytes from the helper.
fn read_frames(mut output: impl Read, sender: mpsc::SyncSender<io::Result<Vec<u8>>>) {
    loop {
        let mut frame = Vec::new();
        loop {
            let mut byte = [0];
            match output.read(&mut byte) {
                Ok(0) => return,
                Ok(_) => frame.push(byte[0]),
                Err(e) => {
                    let _ = sender.send(Err(e));
                    return;
                }
            }
            if frame.len() > FRAME_LIMIT {
                let _ = sender.send(Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "oversized control frame",
                )));
                return;
            }
            if byte[0] == b'\n' {
                break;
            }
        }
        if sender.send(Ok(frame)).is_err() {
            return;
        }
    }
}

// stderr is bounded and used only to classify launchd's explicit missing-service
// diagnostic; no diagnostic text is exposed to callers or logs.
fn launchctl(args: &[&str], timeout: Duration) -> Result<bool> {
    let mut child = Command::new("/bin/launchctl")
        .args(args)
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("LC_ALL", "C")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()?;
    let stderr = child.stderr.take().ok_or(AppleSubprocessError::Operation)?;
    let (send, receive) = mpsc::sync_channel(1);
    thread::spawn(move || {
        let mut bytes = Vec::new();
        let result = stderr.take(4097).read_to_end(&mut bytes);
        let _ = send.send(result.map(|_| bytes));
    });
    let deadline = Instant::now() + timeout;
    loop {
        if let Some(status) = child.try_wait()? {
            let bytes = receive
                .recv_timeout(deadline.saturating_duration_since(Instant::now()))
                .map_err(receive_error)??;
            if status.success() {
                return Ok(true);
            }
            if bytes.len() <= 4096
                && let ["print", service] = args
                && let Some((_, label)) = service.rsplit_once('/')
            {
                let missing = format!("Could not find service \"{label}\" in domain ");
                if bytes
                    .split(|&byte| byte == b'\n')
                    .any(|line| line.starts_with(missing.as_bytes()))
                {
                    return Ok(false);
                }
            }
            return Err(AppleSubprocessError::Operation);
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            return Err(AppleSubprocessError::Timeout);
        }
        thread::sleep(Duration::from_millis(10));
    }
}

impl AppleSubprocessTransport {
    pub fn new(config: AppleSubprocessConfig) -> Result<Self> {
        if !identifier(&config.label)
            || !identifier(&config.workload_id)
            || !config
                .domain
                .strip_prefix("gui/")
                .is_some_and(|v| !v.is_empty() && v.bytes().all(|b| b.is_ascii_digit()))
            || config.timeout.is_zero()
            || config.timeout > Duration::from_secs(3600)
        {
            return Err(AppleSubprocessError::InvalidConfiguration);
        }
        for p in [
            &config.attempt_dir,
            &config.runtime_helper,
            &config.runtime_bundle,
            &config.guest_stdin,
            &config.guest_stdout,
            &config.guest_stderr,
        ] {
            path_text(p)?;
        }
        let plist = config.attempt_dir.join("launchd.plist");
        let bridge_path = config.attempt_dir.join("noko-apple-xpc");
        Ok(Self {
            config,
            plist,
            bridge_path,
            bridge: None,
            pending_reply: false,
            authority: None,
            registered: false,
            bootstrap_sent: false,
            capture: None,
        })
    }
    /// Capture both guest streams up to a combined `limit` bytes and cancel on overflow.
    /// The input descriptor is already open and is transferred to the helper.
    pub fn new_captured(
        config: AppleSubprocessConfig,
        input: fs::File,
        limit: usize,
        cancel: CancellationToken,
    ) -> Result<(Self, AppleOutputCapture)> {
        let flags = rustix::fs::fcntl_getfl(&input).map_err(io::Error::from)?;
        let kind = input.metadata()?.file_type();
        if flags.intersects(rustix::fs::OFlags::WRONLY | rustix::fs::OFlags::RDWR)
            || !(kind.is_file() || kind.is_fifo() || kind.is_char_device())
            || limit == 0
            || limit > 128 * 1024 * 1024
        {
            return Err(AppleSubprocessError::InvalidConfiguration);
        }
        let mut transport = Self::new(config)?;
        let output = AppleOutputCapture::default();
        transport.capture = Some(Captured {
            input: Some(input),
            limit,
            output: output.clone(),
            cancel,
            drains: None,
        });
        Ok((transport, output))
    }

    fn capture_failure(&self) -> Result<()> {
        if let Some(capture) = &self.capture {
            if capture.cancel.is_cancelled() {
                return Err(AppleSubprocessError::Cancelled);
            }
            let (limit_exceeded, read_failed) = capture.output.failed();
            if limit_exceeded {
                return Err(AppleSubprocessError::OutputLimit);
            }
            if read_failed {
                return Err(AppleSubprocessError::OutputRead);
            }
        }
        Ok(())
    }

    fn service(&self) -> String {
        format!("{}/{}", self.config.domain, self.config.label)
    }
    fn control_with_timeout(
        &mut self,
        command: &'static [u8],
        timeout: Duration,
    ) -> Result<Vec<u8>> {
        self.control_until(command, Instant::now() + timeout)
    }

    fn control_until(&mut self, command: &'static [u8], deadline: Instant) -> Result<Vec<u8>> {
        let bridge = self
            .bridge
            .as_mut()
            .ok_or(AppleSubprocessError::Operation)?;
        // A timed-out request may still complete. Drain its response before
        // issuing another command, so replies can never be misattributed.
        if self.pending_reply {
            receive_reply_until(&bridge.replies, deadline)?;
            self.pending_reply = false;
        }
        let (done, finished) = mpsc::sync_channel(1);
        bridge
            .writer
            .send((command, done))
            .map_err(|_| AppleSubprocessError::Operation)?;
        self.pending_reply = true;
        let written = finished
            .recv_timeout(deadline.saturating_duration_since(Instant::now()))
            .map_err(receive_error)?;
        if let Err(error) = written {
            self.pending_reply = false;
            return Err(error.into());
        }
        let reply = receive_reply_until(&bridge.replies, deadline)?;
        self.pending_reply = false;
        Ok(reply)
    }

    fn control(&mut self, command: &'static [u8]) -> Result<Vec<u8>> {
        self.control_with_timeout(command, self.config.timeout)
    }
    fn unit(&mut self, cmd: &'static [u8]) -> Result<()> {
        match self.control(cmd)?.as_slice() {
            b"ok\n" => Ok(()),
            b"error\n" => Err(AppleSubprocessError::Operation),
            _ => Err(AppleSubprocessError::Protocol),
        }
    }
}

impl AppleSubprocessTransport {
    fn register_with_absence(
        &mut self,
        absent: impl FnOnce(&mut Self) -> Result<bool>,
    ) -> Result<()> {
        if self.authority.is_some() {
            return Err(AppleSubprocessError::Operation);
        }
        // Cooperating Noko owners share bounded reusable lock shards. Same-user
        // launchctl clients and administrators remain inside the trusted boundary.
        let dir = PathBuf::from(format!(
            "/tmp/noko-apple-authority-{}",
            noko_fsafe::current_euid()
        ));
        let lock = authority::acquire(&dir, &self.config.domain, &self.config.label)?;
        if !absent(self)? {
            return Err(AppleSubprocessError::Operation);
        }
        let c = &self.config;
        bind_log_sink(&c.runtime_bundle)?;
        let plist = format!(
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\"><dict><key>Label</key><string>{}</string><key>ProgramArguments</key><array><string>{}</string><string>start</string><string>--uuid</string><string>{}</string><string>--root</string><string>{}</string></array><key>MachServices</key><dict><key>{}</key><true/></dict><key>EnvironmentVariables</key><dict><key>CONTAINER_LOG_ROOT</key><string>{}</string></dict><key>StandardOutPath</key><string>/dev/null</string><key>StandardErrorPath</key><string>/dev/null</string></dict></plist>",
            xml(&c.label),
            xml(path_text(&c.runtime_helper)?),
            xml(&c.workload_id),
            xml(path_text(&c.runtime_bundle)?),
            xml(&c.label),
            xml(path_text(&c.attempt_dir.join("logs"))?)
        );
        create_private(&self.plist, plist.as_bytes(), 0o600)?;
        create_private(&self.bridge_path, BRIDGE, 0o700)?;
        // Once launchctl is invoked, a failure or timeout cannot prove that
        // launchd did not create the job. The held lease and prior absence
        // authorize a subsequent exact-label cleanup.
        let plist_path = path_text(&self.plist)?;
        self.authority = Some(lock);
        self.registered = true;
        if launchctl(&["bootstrap", &c.domain, plist_path], c.timeout)? {
            Ok(())
        } else {
            Err(AppleSubprocessError::Operation)
        }
    }
}

impl AppleHelperTransport for AppleSubprocessTransport {
    type Error = AppleSubprocessError;
    fn register(&mut self) -> Result<()> {
        self.register_with_absence(|transport| transport.absent())
    }
    fn bootstrap(&mut self) -> Result<()> {
        let c = &self.config;
        verify_log_sink(&c.runtime_bundle)?;
        let mut command = Command::new(&self.bridge_path);
        command
            .args([&c.label, &c.workload_id])
            .env_clear()
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        if let Some(capture) = &mut self.capture {
            let (control, child_control) = UnixStream::pair()?;
            let (stdout, guest_stdout) = UnixStream::pair()?;
            let (stderr, guest_stderr) = UnixStream::pair()?;
            stdout.shutdown(std::net::Shutdown::Write)?;
            stderr.shutdown(std::net::Shutdown::Write)?;
            let input = capture
                .input
                .take()
                .ok_or(AppleSubprocessError::Operation)?;
            capture.drains = Some(Drains::new(
                stdout,
                stderr,
                capture.limit,
                capture.output.clone(),
            )?);
            // Drop all guest endpoints before finishing readers on any local
            // bootstrap failure; no helper owns them in that case.
            let result = (|| -> Result<Bridge> {
                let mut child = command
                    .stdin(Stdio::from(std::os::fd::OwnedFd::from(child_control)))
                    .spawn()?;
                let descriptors = [input.as_fd(), guest_stdout.as_fd(), guest_stderr.as_fd()];
                let mut space = [MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(3))];
                let mut ancillary = SendAncillaryBuffer::new(&mut space);
                if !ancillary.push(SendAncillaryMessage::ScmRights(&descriptors))
                    || sendmsg(
                        &control,
                        &[io::IoSlice::new(b"F")],
                        &mut ancillary,
                        SendFlags::empty(),
                    )
                    .map_err(io::Error::from)
                    .unwrap_or(0)
                        != 1
                {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err(AppleSubprocessError::Operation);
                }
                let Some(output) = child.stdout.take() else {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err(AppleSubprocessError::Operation);
                };
                Ok(bridge(child, control, output))
            })();
            drop(guest_stdout);
            drop(guest_stderr);
            match result {
                Ok(bridge) => self.bridge = Some(bridge),
                Err(error) => {
                    if let Some(drains) = capture.drains.take() {
                        drains.finish();
                    }
                    return Err(error);
                }
            }
        } else {
            let mut child = command
                .arg(&c.guest_stdin)
                .arg(&c.guest_stdout)
                .arg(&c.guest_stderr)
                .stdin(Stdio::piped())
                .spawn()?;
            let input = child.stdin.take().ok_or(AppleSubprocessError::Operation)?;
            let output = child.stdout.take().ok_or(AppleSubprocessError::Operation)?;
            self.bridge = Some(bridge(child, input, output));
        }
        self.bootstrap_sent = true;
        match self.control(b"bootstrap\n")?.as_slice() {
            b"ok\n" => Ok(()),
            b"not-started\n" => {
                self.bootstrap_sent = false;
                self.bridge.take();
                if let Some(capture) = &mut self.capture
                    && let Some(drains) = capture.drains.take()
                {
                    drains.finish();
                }
                Err(AppleSubprocessError::Operation)
            }
            b"error\n" => Err(AppleSubprocessError::Operation),
            _ => Err(AppleSubprocessError::Protocol),
        }
    }
    fn bootstrap_may_have_started(&self) -> bool {
        self.bootstrap_sent
    }
    fn start(&mut self) -> Result<()> {
        self.unit(b"start\n")
    }
    fn wait(&mut self) -> Result<i64> {
        let deadline = Instant::now() + self.config.timeout;
        loop {
            self.capture_failure()?;
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return Err(AppleSubprocessError::Timeout);
            }
            let reply = match self
                .control_with_timeout(b"wait\n", remaining.min(Duration::from_millis(50)))
            {
                Err(AppleSubprocessError::Timeout) => continue,
                result => result?,
            };
            if reply == b"pending\n" {
                thread::sleep(
                    Duration::from_millis(10)
                        .min(deadline.saturating_duration_since(Instant::now())),
                );
                continue;
            }
            if reply == b"error\n" {
                return Err(AppleSubprocessError::Operation);
            }
            let value = std::str::from_utf8(&reply)
                .ok()
                .and_then(|s| s.strip_prefix("exit "))
                .and_then(|s| s.strip_suffix('\n'))
                .and_then(|s| s.parse().ok());
            self.capture_failure()?;
            return value.ok_or(AppleSubprocessError::Protocol);
        }
    }
    fn kill(&mut self) -> Result<()> {
        match self
            .control_with_timeout(b"kill\n", self.config.timeout.min(Duration::from_secs(2)))?
            .as_slice()
        {
            b"ok\n" => Ok(()),
            b"error\n" => Err(AppleSubprocessError::Operation),
            _ => Err(AppleSubprocessError::Protocol),
        }
    }
    fn stop(&mut self) -> Result<()> {
        self.unit(b"stop\n")
    }
    fn shutdown(&mut self) -> Result<()> {
        let result = self.unit(b"shutdown\n");
        if result.is_ok() {
            self.bridge.take();
            if let Some(capture) = &mut self.capture
                && let Some(drains) = capture.drains.take()
            {
                drains.finish();
            }
        }
        result
    }
    fn unregister(&mut self) -> Result<()> {
        if !self.registered {
            return Ok(());
        }
        if self.absent()? {
            self.registered = false;
            self.authority.take();
            return Ok(());
        }
        // Ownership follows from an attempted bootstrap under the held lease
        // after observing absence, not a racy inspect-then-bootout comparison.
        launchctl(&["bootout", &self.service()], self.config.timeout)?;
        if self.absent()? {
            self.registered = false;
            self.authority.take();
            Ok(())
        } else {
            Err(AppleSubprocessError::Operation)
        }
    }

    fn output_status(&self) -> Result<()> {
        if let Some(capture) = &self.capture {
            let (limit, read) = capture.output.failed();
            if limit {
                return Err(AppleSubprocessError::OutputLimit);
            }
            if read {
                return Err(AppleSubprocessError::OutputRead);
            }
        }
        Ok(())
    }

    fn absent(&mut self) -> Result<bool> {
        // launchctl does not distinguish query errors from absence by status.
        // Failure to query the domain cannot establish absence.
        if !launchctl(&["print", &self.config.domain], self.config.timeout)? {
            return Err(AppleSubprocessError::Operation);
        }
        Ok(!launchctl(
            &["print", &self.service()],
            self.config.timeout,
        )?)
    }
}

impl Drop for AppleSubprocessTransport {
    fn drop(&mut self) {
        self.bridge.take();
    }
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod runtime_test;
