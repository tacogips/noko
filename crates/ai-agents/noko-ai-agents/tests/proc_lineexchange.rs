use noko_ai_agents::{
    core::{ChildEnvironment, EnvMap},
    driver::{
        lineexchange::LineExchange,
        proc::{
            BoundedLineFramer, MAX_STREAM_LINE_BYTES, ProcessError, ProcessRequest, StreamName,
            run_streaming_lines,
        },
    },
};
use noko_clock::SystemClock;
use noko_redact::Redactor;
use proptest::prelude::*;
use std::{sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

#[cfg(unix)]
async fn wait_for_group_absence(pgid: rustix::process::Pid) {
    tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            match rustix::process::test_kill_process_group(pgid) {
                Err(rustix::io::Errno::SRCH) => break,
                Ok(()) => {}
                #[cfg(target_os = "macos")]
                Err(rustix::io::Errno::PERM) => {}
                Err(error) => panic!("unexpected process group check error: {error}"),
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("process group must be gone");
}

fn request(script: &str) -> ProcessRequest {
    ProcessRequest {
        executable: "/bin/sh".into(),
        args: vec!["-c".into(), script.into()],
        cwd: None,
        env: EnvMap::new(),
        extra_env: ChildEnvironment::new(),
        stdin: None,
        kill_grace: Duration::from_millis(50),
        max_stdout_line_bytes: MAX_STREAM_LINE_BYTES,
        max_stderr_line_bytes: MAX_STREAM_LINE_BYTES,
    }
}
proptest! {
    #[test]
    fn chunk_boundaries_preserve_records(data in prop::collection::vec(any::<u8>(), 0..1000), size in 1usize..40) {
        let mut frame = BoundedLineFramer::new(1000);
        let mut actual = Vec::new();
        for chunk in data.chunks(size) { actual.extend(frame.push_chunk(chunk).unwrap()); }
        if let Some(last) = frame.finish().unwrap() { actual.push(last); }
        let expected: Vec<Vec<u8>> = data.split(|b| *b == b'\n').enumerate().filter_map(|(i, x)| if x.is_empty() && i == data.iter().filter(|b| **b == b'\n').count() { None } else { Some(x.to_vec()) }).collect();
        prop_assert_eq!(actual, expected);
    }
}
#[test]
fn exact_limit_and_overflow() {
    let mut f = BoundedLineFramer::new(MAX_STREAM_LINE_BYTES);
    assert!(
        f.push_chunk(&vec![b'x'; MAX_STREAM_LINE_BYTES])
            .unwrap()
            .is_empty()
    );
    assert_eq!(f.push_chunk(b"\n").unwrap()[0].len(), MAX_STREAM_LINE_BYTES);
    assert!(
        f.push_chunk(&vec![b'x'; MAX_STREAM_LINE_BYTES])
            .unwrap()
            .is_empty()
    );
    assert_eq!(f.push_chunk(b"x"), Err(MAX_STREAM_LINE_BYTES));
}
#[tokio::test]
async fn streams_lines_and_redacts_stderr() {
    let mut redactor = Redactor::new();
    redactor.register_secret("sensitive-value");
    let received = Arc::new(std::sync::Mutex::new(Vec::new()));
    let captured = Arc::clone(&received);
    let result = run_streaming_lines(
        request("printf 'one\\ntwo\\n'; printf 'sensitive-value' >&2"),
        CancellationToken::new(),
        Arc::new(SystemClock),
        &redactor,
        move |line| {
            let captured = Arc::clone(&captured);
            Box::pin(async move {
                assert!(line == b"one" || line == b"two");
                captured.lock().unwrap().push(line);
                Ok(())
            })
        },
    )
    .await
    .unwrap();
    assert_eq!(
        *received.lock().unwrap(),
        vec![b"one".to_vec(), b"two".to_vec()]
    );
    assert_eq!(result.exit_code, 0);
    assert!(result.stderr_tail.contains("[REDACTED]"));
    assert!(!result.stderr_tail.contains("sensitive-value"));
}
#[tokio::test]
async fn each_stream_is_bounded() {
    for (script, stream) in [
        ("yes x | tr -d '\\n'", StreamName::Stdout),
        ("yes x | tr -d '\\n' >&2", StreamName::Stderr),
    ] {
        let mut req = request(script);
        req.max_stdout_line_bytes = 128;
        req.max_stderr_line_bytes = 128;
        let result = run_streaming_lines(
            req,
            CancellationToken::new(),
            Arc::new(SystemClock),
            &Redactor::new(),
            |_| Box::pin(async { Ok(()) }),
        )
        .await;
        assert!(
            matches!(result, Err(ProcessError::OutputLimitExceeded { stream: actual, limit: 128 }) if actual == stream)
        );
    }
}
#[tokio::test]
async fn line_exchange_round_trip() {
    let mut exchange = LineExchange::spawn(
        request("read x; printf '%s\\n' \"$x\""),
        Arc::new(SystemClock),
        Redactor::new(),
    )
    .await
    .unwrap();
    let cancel = CancellationToken::new();
    exchange.write_line(b"hello", &cancel).await.unwrap();
    assert_eq!(
        exchange.read_line(&cancel).await.unwrap(),
        Some(b"hello".to_vec())
    );
    assert_eq!(exchange.close().await.unwrap().exit_code, 0);
}
#[tokio::test]
async fn cancellation_ends_child() {
    let token = CancellationToken::new();
    token.cancel();
    let result = run_streaming_lines(
        request("sleep 10"),
        token,
        Arc::new(SystemClock),
        &Redactor::new(),
        |_| Box::pin(async { Ok(()) }),
    )
    .await;
    assert!(matches!(result, Err(ProcessError::Cancelled)));
}

#[tokio::test]
async fn actual_stream_limits_enforced() {
    for (script, stream) in [
        ("yes x | tr -d '\\n'", StreamName::Stdout),
        ("yes x | tr -d '\\n' >&2", StreamName::Stderr),
    ] {
        let result = tokio::time::timeout(
            Duration::from_secs(10),
            run_streaming_lines(
                request(script),
                CancellationToken::new(),
                Arc::new(SystemClock),
                &Redactor::new(),
                |_| Box::pin(async { Ok(()) }),
            ),
        )
        .await
        .unwrap();
        assert!(
            matches!(result, Err(ProcessError::OutputLimitExceeded { stream: actual, limit: MAX_STREAM_LINE_BYTES }) if actual == stream)
        );
    }
}

#[tokio::test]
async fn stderr_tail_redacts_before_truncation() {
    let mut redactor = Redactor::new();
    redactor.register_secret("a-secret-crossing-the-tail-boundary");
    let result = run_streaming_lines(request("head -c 100 /dev/zero | tr '\\0' p >&2; printf 'a-secret-crossing-the-tail-boundary' >&2; head -c 2030 /dev/zero | tr '\\0' x >&2; exit 3"), CancellationToken::new(), Arc::new(SystemClock), &redactor, |_| Box::pin(async { Ok(()) })).await;
    let Err(ProcessError::NonZeroExit { code, stderr_tail }) = result else {
        panic!("expected nonzero exit")
    };
    assert_eq!(code, 3);
    assert_eq!(stderr_tail.len(), 2048);
    assert!(stderr_tail.contains("[REDACTED]"));
    assert!(stderr_tail.len() <= 2048);
    assert!(!stderr_tail.contains("secret-crossing"));
    assert!(!stderr_tail.contains("a-secret"));
    assert!(!stderr_tail.contains("tail-boundary"));
    assert!(!stderr_tail.contains("boundary"));
    assert!(stderr_tail.ends_with(&"x".repeat(2030)));
}

#[cfg(unix)]
#[test]
fn signal_exit_maps_to_conventional_code() {
    use std::os::unix::process::ExitStatusExt;
    assert_eq!(
        noko_ai_agents::driver::proc::exit_code(std::process::ExitStatus::from_raw(9)),
        137
    );
}

#[tokio::test]
async fn line_exchange_cancel_interrupts_read() {
    let mut exchange = LineExchange::spawn(
        request("trap '' TERM; sleep 30 & printf '%s\\n' $$; wait"),
        Arc::new(SystemClock),
        Redactor::new(),
    )
    .await
    .unwrap();
    let token = CancellationToken::new();
    let pgid_line = tokio::time::timeout(Duration::from_secs(3), exchange.read_line(&token))
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    #[cfg(unix)]
    let pgid =
        rustix::process::Pid::from_raw(std::str::from_utf8(&pgid_line).unwrap().parse().unwrap())
            .unwrap();
    let delayed = token.clone();
    let task = tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(100)).await;
        delayed.cancel();
    });
    let result = tokio::time::timeout(Duration::from_secs(3), exchange.read_line(&token))
        .await
        .unwrap();
    assert!(matches!(result, Err(ProcessError::Cancelled)));
    task.await.unwrap();
    #[cfg(unix)]
    wait_for_group_absence(pgid).await;
}

#[cfg(unix)]
#[tokio::test]
async fn cancellation_sweeps_term_ignoring_group() {
    use rustix::process::Pid;
    let dir = tempfile::tempdir().unwrap();
    let pidfile = dir.path().join("pgid");
    let mut req = request("trap '' TERM; sleep 30 & printf '%s' $$ > \"$PIDFILE\"; wait");
    req.env
        .insert("PIDFILE".into(), pidfile.to_string_lossy().into_owned());
    let cancel = CancellationToken::new();
    let worker_cancel = cancel.clone();
    let worker = tokio::spawn(async move {
        run_streaming_lines(
            req,
            worker_cancel,
            Arc::new(SystemClock),
            &Redactor::new(),
            |_| Box::pin(async { Ok(()) }),
        )
        .await
    });
    let pgid = tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            if let Ok(text) = std::fs::read_to_string(&pidfile)
                && let Ok(pid) = text.parse::<i32>()
            {
                break Pid::from_raw(pid).unwrap();
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    cancel.cancel();
    assert!(matches!(
        tokio::time::timeout(Duration::from_secs(3), worker)
            .await
            .unwrap()
            .unwrap(),
        Err(ProcessError::Cancelled)
    ));
    wait_for_group_absence(pgid).await;
}

#[tokio::test]
async fn pending_callback_does_not_block_stderr_overflow() {
    let mut req = request("printf 'ready\\n'; sleep 0.2; printf '%0200d' 0 >&2; sleep 30");
    req.max_stderr_line_bytes = 128;
    let entered = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let observed = Arc::clone(&entered);
    let result = tokio::time::timeout(
        Duration::from_secs(3),
        run_streaming_lines(
            req,
            CancellationToken::new(),
            Arc::new(SystemClock),
            &Redactor::new(),
            move |_| {
                observed.store(true, std::sync::atomic::Ordering::SeqCst);
                Box::pin(std::future::pending())
            },
        ),
    )
    .await
    .unwrap();
    assert!(entered.load(std::sync::atomic::Ordering::SeqCst));
    assert!(matches!(
        result,
        Err(ProcessError::OutputLimitExceeded {
            stream: StreamName::Stderr,
            limit: 128
        })
    ));
}

#[tokio::test]
async fn pending_callback_remains_cancellable() {
    let token = CancellationToken::new();
    let (entered_tx, entered_rx) = tokio::sync::oneshot::channel();
    let mut entered_tx = Some(entered_tx);
    let runner = tokio::spawn({
        let token = token.clone();
        async move {
            run_streaming_lines(
                request("printf 'ready\\n'; sleep 30"),
                token,
                Arc::new(SystemClock),
                &Redactor::new(),
                move |_| {
                    if let Some(tx) = entered_tx.take() {
                        let _ = tx.send(());
                    }
                    Box::pin(std::future::pending())
                },
            )
            .await
        }
    });
    tokio::time::timeout(Duration::from_secs(3), entered_rx)
        .await
        .unwrap()
        .unwrap();
    token.cancel();
    assert!(matches!(
        tokio::time::timeout(Duration::from_secs(3), runner)
            .await
            .unwrap()
            .unwrap(),
        Err(ProcessError::Cancelled)
    ));
}

#[tokio::test]
async fn stdin_is_delivered_across_chunks() {
    let mut req = request("cat");
    let input = vec![b'a'; 64 * 1024];
    req.stdin = Some(input.clone());
    let lines = Arc::new(std::sync::Mutex::new(Vec::new()));
    let captured = Arc::clone(&lines);
    let outcome = run_streaming_lines(
        req,
        CancellationToken::new(),
        Arc::new(SystemClock),
        &Redactor::new(),
        move |line| {
            let captured = Arc::clone(&captured);
            Box::pin(async move {
                captured.lock().unwrap().push(line);
                Ok(())
            })
        },
    )
    .await
    .unwrap();
    assert_eq!(outcome.exit_code, 0);
    assert_eq!(*lines.lock().unwrap(), vec![input]);
}

#[tokio::test]
async fn early_stdin_close_preserves_exit_and_diagnostics() {
    let mut redactor = Redactor::new();
    redactor.register_secret("auth-secret");
    for code in [0, 7] {
        let mut req = request(&format!("printf 'auth-secret failed\\n' >&2; exit {code}"));
        req.stdin = Some(vec![b'a'; 256 * 1024]);
        let result = run_streaming_lines(
            req,
            CancellationToken::new(),
            Arc::new(SystemClock),
            &redactor,
            |_| Box::pin(async { Ok(()) }),
        )
        .await;
        let tail = if code == 0 {
            result.unwrap().stderr_tail
        } else {
            match result {
                Err(ProcessError::NonZeroExit {
                    code: 7,
                    stderr_tail,
                }) => stderr_tail,
                other => panic!("unexpected result: {other:?}"),
            }
        };
        assert!(tail.contains("[REDACTED] failed"));
        assert!(!tail.contains("auth-secret"));
    }
}

#[tokio::test]
async fn precancelled_runner_does_not_spawn() {
    let dir = tempfile::tempdir().unwrap();
    let marker = dir.path().join("marker");
    let mut req = request("touch \"$MARKER\"");
    req.env
        .insert("MARKER".into(), marker.to_string_lossy().into_owned());
    let token = CancellationToken::new();
    token.cancel();
    let result = run_streaming_lines(req, token, Arc::new(SystemClock), &Redactor::new(), |_| {
        Box::pin(async { Ok(()) })
    })
    .await;
    assert!(matches!(result, Err(ProcessError::Cancelled)));
    assert!(!marker.exists());
}

#[tokio::test]
async fn precancelled_exchange_write_stops_child_without_writing() {
    let dir = tempfile::tempdir().unwrap();
    let marker = dir.path().join("marker");
    let mut req = request("read x; printf '%s' \"$x\" > \"$MARKER\"");
    req.env
        .insert("MARKER".into(), marker.to_string_lossy().into_owned());
    let mut exchange = LineExchange::spawn(req, Arc::new(SystemClock), Redactor::new())
        .await
        .unwrap();
    let token = CancellationToken::new();
    token.cancel();
    assert!(matches!(
        exchange.write_line(b"ping", &token).await,
        Err(ProcessError::Cancelled)
    ));
    assert!(!marker.exists());
}

#[tokio::test]
async fn precancelled_exchange_read_does_not_return_buffered_line() {
    let mut exchange = LineExchange::spawn(
        request("printf 'first\\nsecond\\n'; sleep 30"),
        Arc::new(SystemClock),
        Redactor::new(),
    )
    .await
    .unwrap();
    let token = CancellationToken::new();
    assert_eq!(
        exchange.read_line(&token).await.unwrap(),
        Some(b"first".to_vec())
    );
    token.cancel();
    assert!(matches!(
        exchange.read_line(&token).await,
        Err(ProcessError::Cancelled)
    ));
}

#[cfg(unix)]
#[tokio::test]
async fn dropping_streaming_runner_kills_process_group() {
    let (tx, rx) = tokio::sync::oneshot::channel();
    let mut tx = Some(tx);
    let worker = tokio::spawn(async move {
        run_streaming_lines(
            request("sleep 30 & printf '%s\\n' $$; wait"),
            CancellationToken::new(),
            Arc::new(SystemClock),
            &Redactor::new(),
            move |line| {
                if let Some(tx) = tx.take() {
                    let _ = tx.send(line);
                }
                Box::pin(async { Ok(()) })
            },
        )
        .await
    });
    let line = tokio::time::timeout(Duration::from_secs(3), rx)
        .await
        .unwrap()
        .unwrap();
    let pgid = rustix::process::Pid::from_raw(std::str::from_utf8(&line).unwrap().parse().unwrap())
        .unwrap();
    worker.abort();
    let _ = worker.await;
    let absent = tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            if rustix::process::test_kill_process_group(pgid).is_err() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await;
    if absent.is_err() {
        let _ = rustix::process::kill_process_group(pgid, rustix::process::Signal::KILL);
    }
    assert!(absent.is_ok(), "dropping runner leaked its process group");
}

#[cfg(unix)]
#[tokio::test]
async fn dropping_line_exchange_kills_process_group() {
    let mut exchange = LineExchange::spawn(
        request("sleep 30 & printf '%s\\n' $$; wait"),
        Arc::new(SystemClock),
        Redactor::new(),
    )
    .await
    .unwrap();
    let line = tokio::time::timeout(
        Duration::from_secs(3),
        exchange.read_line(&CancellationToken::new()),
    )
    .await
    .unwrap()
    .unwrap()
    .unwrap();
    let pgid = rustix::process::Pid::from_raw(std::str::from_utf8(&line).unwrap().parse().unwrap())
        .unwrap();
    drop(exchange);
    wait_for_group_absence(pgid).await;
}
