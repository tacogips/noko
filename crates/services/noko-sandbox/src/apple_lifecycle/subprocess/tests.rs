use super::*;
use std::io::{BufRead, BufReader, Cursor};

struct NotifyWait<W> {
    inner: W,
    notified: Option<mpsc::Sender<()>>,
}

impl<W: Write> Write for NotifyWait<W> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let written = self.inner.write(bytes)?;
        if bytes.starts_with(b"wait\n")
            && written == bytes.len()
            && let Some(notified) = self.notified.take()
        {
            let _ = notified.send(());
        }
        Ok(written)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

fn test_transport() -> AppleSubprocessTransport {
    let dir = std::env::temp_dir();
    let path = dir.join("unused");
    AppleSubprocessTransport::new(AppleSubprocessConfig {
        label: "test.label".into(),
        workload_id: "test-id".into(),
        domain: "gui/1".into(),
        attempt_dir: dir,
        runtime_helper: path.clone(),
        runtime_bundle: path.clone(),
        guest_stdin: path.clone(),
        guest_stdout: path.clone(),
        guest_stderr: path,
        timeout: Duration::from_secs(1),
    })
    .unwrap()
}

#[test]
fn failed_native_bootstrap_closes_transferred_descriptors() {
    let directory = tempfile::tempdir().unwrap();
    let executable = directory.path().join("bridge");
    create_private(&executable, BRIDGE, 0o700).unwrap();
    let (mut control, child_control) = UnixStream::pair().unwrap();
    let (mut stdout, guest_stdout) = UnixStream::pair().unwrap();
    let (mut stderr, guest_stderr) = UnixStream::pair().unwrap();
    stdout
        .set_read_timeout(Some(Duration::from_secs(2)))
        .unwrap();
    stderr
        .set_read_timeout(Some(Duration::from_secs(2)))
        .unwrap();
    let input = fs::File::open("/dev/null").unwrap();
    let mut child = Command::new(executable)
        .args(["noko.invalid.missing-service", "test-id"])
        .stdin(Stdio::from(std::os::fd::OwnedFd::from(child_control)))
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let descriptors = [input.as_fd(), guest_stdout.as_fd(), guest_stderr.as_fd()];
    let mut space = [MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(3))];
    let mut ancillary = SendAncillaryBuffer::new(&mut space);
    assert!(ancillary.push(SendAncillaryMessage::ScmRights(&descriptors)));
    assert_eq!(
        sendmsg(
            &control,
            &[io::IoSlice::new(b"F")],
            &mut ancillary,
            SendFlags::empty()
        )
        .unwrap(),
        1
    );
    drop((input, guest_stdout, guest_stderr));
    control.write_all(b"bootstrap\n").unwrap();
    let mut reply = String::new();
    let mut replies = BufReader::new(child.stdout.take().unwrap());
    replies.read_line(&mut reply).unwrap();
    assert_eq!(reply, "not-started\n");
    // The first request left a service connection, so a retry must not
    // falsely claim that no prior bootstrap could require cleanup.
    control.write_all(b"bootstrap\n").unwrap();
    reply.clear();
    replies.read_line(&mut reply).unwrap();
    assert_eq!(reply, "error\n");
    let mut byte = [0];
    let out_result = stdout.read(&mut byte);
    let err_result = stderr.read(&mut byte);
    drop(control);
    let status = child.wait().unwrap();
    assert!(status.success());
    assert_eq!(out_result.unwrap(), 0);
    assert_eq!(err_result.unwrap(), 0);
}

#[test]
fn early_registration_failures_release_authority() {
    let attempt = tempfile::tempdir().unwrap();
    let mut first = test_transport();
    first.config.label = format!("noko.lease-test.{}", std::process::id());
    first.config.attempt_dir = attempt.path().join("missing");
    first.plist = first.config.attempt_dir.join("launchd.plist");
    first.bridge_path = first.config.attempt_dir.join("bridge");
    let mut second = test_transport();
    second.config.label = first.config.label.clone();
    second.config.attempt_dir = first.config.attempt_dir.clone();
    second.plist = first.plist.clone();
    second.bridge_path = first.bridge_path.clone();

    assert!(first.register_with_absence(|_| Ok(false)).is_err());
    assert!(first.authority.is_none());
    assert!(!first.registered);
    let mut queried = false;
    assert!(
        second
            .register_with_absence(|_| {
                queried = true;
                Ok(true)
            })
            .is_err()
    );
    assert!(queried, "the second owner must acquire the released lease");
    assert!(second.authority.is_none());
    assert!(!second.registered);
    queried = false;
    assert!(
        first
            .register_with_absence(|_| {
                queried = true;
                Ok(false)
            })
            .is_err()
    );
    assert!(queried, "a setup failure must release the lease too");
}

#[test]
fn log_sink_requires_private_bundle_and_rejects_replacement() {
    let bundle = tempfile::tempdir().unwrap();
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(bundle.path(), fs::Permissions::from_mode(0o700)).unwrap();
    bind_log_sink(bundle.path()).unwrap();
    verify_log_sink(bundle.path()).unwrap();
    assert!(bind_log_sink(bundle.path()).is_err());
    fs::remove_file(bundle.path().join("stdio.log")).unwrap();
    fs::write(bundle.path().join("stdio.log"), b"unbounded").unwrap();
    assert!(verify_log_sink(bundle.path()).is_err());
}

#[test]
fn disconnected_reply_is_not_a_timeout() {
    let mut transport = test_transport();
    let child = Command::new("/usr/bin/true").spawn().unwrap();
    let (writer, _receiver) = mpsc::channel();
    let (sender, replies) = mpsc::sync_channel(1);
    drop(sender);
    transport.bridge = Some(Bridge {
        child,
        writer,
        replies,
    });
    transport.pending_reply = true;
    assert!(matches!(
        transport.control(b"kill\n"),
        Err(AppleSubprocessError::Operation)
    ));
}

#[test]
fn failed_write_does_not_leave_pending_reply() {
    let mut transport = test_transport();
    let child = Command::new("/usr/bin/true").spawn().unwrap();
    let (writer, receiver) = mpsc::channel::<(&'static [u8], mpsc::SyncSender<io::Result<()>>)>();
    let (_sender, replies) = mpsc::sync_channel(1);
    thread::spawn(move || {
        let (_, done) = receiver.recv().unwrap();
        done.send(Err(io::Error::from(io::ErrorKind::BrokenPipe)))
            .unwrap();
    });
    transport.bridge = Some(Bridge {
        child,
        writer,
        replies,
    });
    assert!(matches!(
        transport.control(b"kill\n"),
        Err(AppleSubprocessError::Io(_))
    ));
    assert!(!transport.pending_reply);
}

#[test]
fn control_reader_rejects_oversized_reply() {
    let (sender, receiver) = mpsc::sync_channel(1);
    read_frames(Cursor::new(vec![b'x'; FRAME_LIMIT + 1]), sender);
    assert_eq!(
        receiver.recv().unwrap().unwrap_err().kind(),
        io::ErrorKind::InvalidData
    );
}

#[test]
fn control_timeout_drains_old_reply_before_kill() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().canonicalize().unwrap();
    let path = dir.join("unused");
    let config = AppleSubprocessConfig {
        label: "test.label".into(),
        workload_id: "test-id".into(),
        domain: "gui/1".into(),
        attempt_dir: dir,
        runtime_helper: path.clone(),
        runtime_bundle: path.clone(),
        guest_stdin: path.clone(),
        guest_stdout: path.clone(),
        guest_stderr: path,
        timeout: Duration::from_secs(2),
    };
    let mut transport = AppleSubprocessTransport::new(config).unwrap();
    let mut child = Command::new("/bin/sh").args(["-c", "while IFS= read -r command; do case $command in wait) sleep 0.2; printf 'pending\\n';; kill) printf 'ok\\n';; esac; done"]).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn().unwrap();
    let input = child.stdin.take().unwrap();
    let output = child.stdout.take().unwrap();
    transport.bridge = Some(bridge(child, input, output));
    assert!(matches!(
        transport.control_with_timeout(b"wait\n", Duration::from_millis(20)),
        Err(AppleSubprocessError::Timeout)
    ));
    assert!(transport.kill().is_ok());
}

#[test]
fn cancellation_interrupts_wait_and_preserves_bridge_for_kill() {
    let mut transport = test_transport();
    let cancel = CancellationToken::new();
    transport.capture = Some(Captured {
        input: None,
        limit: 128,
        output: AppleOutputCapture::default(),
        cancel: cancel.clone(),
        drains: None,
    });
    let mut child = Command::new("/bin/sh").args(["-c", "while IFS= read -r command; do case $command in wait) printf 'pending\\n';; kill) printf 'ok\\n';; esac; done"]).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn().unwrap();
    let input = child.stdin.take().unwrap();
    let output = child.stdout.take().unwrap();
    let (wait_sent, wait_received) = mpsc::channel();
    transport.bridge = Some(bridge(
        child,
        NotifyWait {
            inner: input,
            notified: Some(wait_sent),
        },
        output,
    ));
    let token = cancel.clone();
    let cancelling = thread::spawn(move || {
        wait_received.recv_timeout(Duration::from_secs(2)).unwrap();
        token.cancel();
    });
    assert!(matches!(
        transport.wait(),
        Err(AppleSubprocessError::Cancelled)
    ));
    cancelling.join().unwrap();
    assert!(transport.kill().is_ok());
}

#[test]
fn overflow_interrupts_inflight_wait_and_preserves_bridge_for_kill() {
    let mut transport = test_transport();
    let capture = AppleOutputCapture::default();
    let (out, mut writer) = UnixStream::pair().unwrap();
    let (err, err_writer) = UnixStream::pair().unwrap();
    let drains = Drains::new(out, err, 4, capture.clone()).unwrap();
    transport.capture = Some(Captured {
        input: None,
        limit: 4,
        output: capture,
        cancel: CancellationToken::new(),
        drains: Some(drains),
    });
    let mut child = Command::new("/bin/sh").args(["-c", "while IFS= read -r command; do case $command in wait) printf 'pending\\n';; kill) printf 'ok\\n';; esac; done"]).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn().unwrap();
    let input = child.stdin.take().unwrap();
    let output = child.stdout.take().unwrap();
    let (wait_sent, wait_received) = mpsc::channel();
    transport.bridge = Some(bridge(
        child,
        NotifyWait {
            inner: input,
            notified: Some(wait_sent),
        },
        output,
    ));
    let producing = thread::spawn(move || {
        wait_received.recv_timeout(Duration::from_secs(2)).unwrap();
        writer.write_all(b"overflow").unwrap();
        drop(err_writer);
    });
    assert!(matches!(
        transport.wait(),
        Err(AppleSubprocessError::OutputLimit)
    ));
    producing.join().unwrap();
    assert!(transport.kill().is_ok());
}

#[test]
fn wait_timeout_preserves_bridge_for_kill() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().canonicalize().unwrap();
    let path = dir.join("unused");
    let config = AppleSubprocessConfig {
        label: "test.label".into(),
        workload_id: "test-id".into(),
        domain: "gui/1".into(),
        attempt_dir: dir,
        runtime_helper: path.clone(),
        runtime_bundle: path.clone(),
        guest_stdin: path.clone(),
        guest_stdout: path.clone(),
        guest_stderr: path,
        timeout: Duration::from_millis(150),
    };
    let mut transport = AppleSubprocessTransport::new(config).unwrap();
    let mut child = Command::new("/bin/sh").args(["-c", "while IFS= read -r command; do case $command in wait) printf 'pending\\n';; kill) printf 'ok\\n';; esac; done"]).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn().unwrap();
    let input = child.stdin.take().unwrap();
    let output = child.stdout.take().unwrap();
    transport.bridge = Some(bridge(child, input, output));
    assert!(matches!(
        transport.wait(),
        Err(AppleSubprocessError::Timeout)
    ));
    assert!(transport.kill().is_ok());
}
