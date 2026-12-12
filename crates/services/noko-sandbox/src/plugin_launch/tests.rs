#[cfg(target_os = "macos")]
mod build_hook;

use super::*;

use std::{fs, path::PathBuf};

struct Fixture {
    _temp: tempfile::TempDir,
    host: HostPaths,
    policy: SandboxPolicy,
}

impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir_in("/tmp").unwrap();
        let base = temp.path().canonicalize().unwrap();
        let host = HostPaths {
            app_root: base.join("app"),
            owner_home: base.join("owner"),
            state_dir: base.join("state"),
        };
        let working_dir = base.join("installed");
        for path in [
            &host.app_root,
            &host.owner_home,
            &host.state_dir,
            &working_dir,
        ] {
            fs::create_dir(path).unwrap();
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
            }
        }
        let policy = SandboxPolicy {
            backend: SandboxBackend::Auto,
            ipc: SandboxIpcProfile::PluginIpc,
            network: NetworkPolicy::Denied,
            working_dir,
            read_paths: vec![],
            write_paths: vec![],
            deny_write_paths: Vec::new(),
            credential_paths: vec![],
            environment: Default::default(),
        };
        Self {
            _temp: temp,
            host,
            policy,
        }
    }

    #[cfg(unix)]
    fn socket(&self) -> (PathBuf, std::os::unix::net::UnixListener) {
        let socket = self.host.app_root.join("plugin/plugin-api.sock");
        fs::create_dir(socket.parent().unwrap()).unwrap();
        let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
        (socket, listener)
    }
}

#[cfg(unix)]
#[test]
fn read_only_plugin_cwd_rejects_overlapping_mounts() {
    let mut fixture = Fixture::new();
    let (_socket, _listener) = fixture.socket();
    let admitted =
        validate_with_working_access(&fixture.policy, &fixture.host, PluginRootAccess::ReadOnly)
            .unwrap();
    assert!(admitted.read_paths().contains(&fixture.policy.working_dir));
    assert!(!admitted.write_paths().contains(&fixture.policy.working_dir));
    let sub = fixture.policy.working_dir.join("child");
    fs::create_dir(&sub).unwrap();
    for path in [&fixture.policy.working_dir, &sub] {
        fixture.policy.write_paths = vec![path.clone()];
        assert!(
            validate_with_working_access(
                &fixture.policy,
                &fixture.host,
                PluginRootAccess::ReadOnly
            )
            .is_err()
        );
    }
}

#[test]
fn plugin_environment_is_finite_and_preserves_the_sandbox_socket() {
    let bearer = format!("noko_plg_{}", "a".repeat(43));
    let command = || {
        let mut spec = CommandSpec::new("/usr/bin/true");
        spec.env
            .push(("NOKO_SOCKET_PATH".into(), "/fixture/plugin.sock".into()));
        spec
    };
    for key in ["NOKO_SOCKET_PATH", "HOME", "PATH", TOKEN, "NOKO_API_URL"] {
        let mut command = command();
        assert!(
            inject_environment(
                &mut command,
                vec![(key.into(), "fixture".into())],
                &bearer,
                false
            )
            .is_err()
        );
        assert_eq!(command.env.len(), 1);
    }
    let mut command = command();
    assert!(
        inject_environment(
            &mut command,
            vec![
                ("NOKO_PLUGIN_ID".into(), "fixture".into()),
                ("NOKO_PLUGIN_ID".into(), "other".into())
            ],
            &bearer,
            false
        )
        .is_err()
    );
    assert!(inject_environment(&mut command, vec![], "invalid", false).is_err());
    inject_environment(
        &mut command,
        vec![("NOKO_PLUGIN_ID".into(), "fixture".into())],
        &bearer,
        false,
    )
    .unwrap();
    assert!(
        command
            .env
            .iter()
            .any(|(key, value)| key == TOKEN && value == &bearer)
    );
    assert!(!command.args.iter().any(|value| value.contains(&bearer)));
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn real_seatbelt_plugin_preparation_separates_read_only_and_staged_write() {
    let fixture = Fixture::new();
    let (_socket, _listener) = fixture.socket();
    let runner = noko_procrun::SystemProcessRunner;
    let executable = Path::new("/usr/bin/touch");
    let identity = path_info(executable).unwrap().identity;
    let bearer = format!("noko_plg_{}", "a".repeat(43));
    for (access, should_write) in [
        (PluginRootAccess::ReadOnly, false),
        (PluginRootAccess::Writable, true),
    ] {
        let mut command = CommandSpec::new(executable);
        command.args.push("fixture-output".into());
        let prepared = prepare_plugin_launch(
            &fixture.policy,
            &fixture.host,
            command,
            access,
            identity,
            &runner,
            CancellationToken::new(),
        )
        .await
        .unwrap();
        assert_eq!(prepared.command.path, Path::new("/usr/bin/sandbox-exec"));
        assert!(!prepared.command.env.iter().any(|(key, _)| key == TOKEN));
        let result = prepared
            .run_with_plugin_environment(vec![], &bearer, &runner, CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(result.exit_code == 0, should_write);
        assert_eq!(
            fixture.policy.working_dir.join("fixture-output").is_file(),
            should_write
        );
    }
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn replaced_executable_cannot_receive_a_bearer() {
    use std::os::unix::fs::PermissionsExt;

    let fixture = Fixture::new();
    let (_socket, _listener) = fixture.socket();
    let path = fixture.policy.working_dir.join("engine");
    fs::copy("/usr/bin/true", &path).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
    let runner = noko_procrun::SystemProcessRunner;
    let prepared = prepare_plugin_launch(
        &fixture.policy,
        &fixture.host,
        CommandSpec::new(&path),
        PluginRootAccess::ReadOnly,
        path_info(&path).unwrap().identity,
        &runner,
        CancellationToken::new(),
    )
    .await
    .unwrap();
    fs::rename(&path, path.with_extension("original")).unwrap();
    fs::copy("/usr/bin/true", &path).unwrap();
    let result = prepared
        .run_with_plugin_environment(
            vec![],
            &format!("noko_plg_{}", "a".repeat(43)),
            &runner,
            CancellationToken::new(),
        )
        .await;
    assert!(matches!(result, Err(ProcrunError::InvalidCommand(_))));
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn failed_confinement_probe_never_exposes_environment_or_prepared_launch() {
    use std::{
        future::Future,
        pin::Pin,
        sync::atomic::{AtomicUsize, Ordering},
    };

    struct RefusingRunner(AtomicUsize);

    impl ProcessRunner for RefusingRunner {
        fn run<'a>(
            &'a self,
            spec: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            self.0.fetch_add(1, Ordering::SeqCst);
            assert_eq!(spec.path, Path::new("/usr/bin/sandbox-exec"));
            assert_eq!(spec.args.last().map(String::as_str), Some("/usr/bin/true"));
            assert!(spec.env.is_empty());
            assert!(!spec.inherit_env);
            assert!(spec.stdin.is_none());
            Box::pin(async {
                Ok(RunResult {
                    exit_code: 2,
                    ..RunResult::default()
                })
            })
        }
    }

    let mut fixture = Fixture::new();
    let (_socket, _listener) = fixture.socket();
    fixture
        .policy
        .environment
        .insert("INVENTED_POLICY_VALUE".into(), "synthetic".into());
    let runner = RefusingRunner(AtomicUsize::new(0));
    let command = CommandSpec::new("/usr/bin/touch");
    let identity = path_info(&command.path).unwrap().identity;
    let result = prepare_plugin_launch(
        &fixture.policy,
        &fixture.host,
        command,
        PluginRootAccess::ReadOnly,
        identity,
        &runner,
        CancellationToken::new(),
    )
    .await;
    assert!(matches!(
        result,
        Err(SandboxError::PolicyBlocked(
            "token-free plugin confinement probe failed"
        ))
    ));
    assert_eq!(runner.0.load(Ordering::SeqCst), 1);
}

#[test]
fn stream_framer_redacts_discards_and_stops() {
    use noko_procrun::StreamKind;
    use std::sync::{Arc, Mutex};
    use zeroize::Zeroizing;
    let lines = Arc::new(Mutex::new(Vec::new()));
    let captured = lines.clone();
    let output = stream::PluginStreamOutput {
        sink: Arc::new(move |line| {
            captured.lock().unwrap().push(line.to_vec());
            true
        }),
        max_line_bytes: 40,
    };
    let (_, callback) = stream::framer(
        output,
        vec![
            Zeroizing::new(b"bearer-secret".to_vec()),
            Zeroizing::new(b"grant-secret".to_vec()),
        ],
        CancellationToken::new(),
    );
    callback(StreamKind::Stdout, b"bearer-");
    callback(StreamKind::Stdout, b"secret grant-secret seven77\n");
    callback(StreamKind::Stderr, b"hidden\n");
    callback(StreamKind::Stdout, &[b'x'; 41]);
    callback(StreamKind::Stdout, b"\nnext\ntail");
    assert_eq!(
        *lines.lock().unwrap(),
        vec![b"[REDACTED] [REDACTED] seven77".to_vec(), b"next".to_vec()]
    );
    let cancel = CancellationToken::new();
    let (_, callback) = stream::framer(
        stream::PluginStreamOutput {
            sink: Arc::new(|_| false),
            max_line_bytes: 10,
        },
        vec![],
        cancel.clone(),
    );
    callback(StreamKind::Stdout, b"stop\n");
    assert!(cancel.is_cancelled());
}

#[test]
fn stream_grants_reject_reserved_duplicate_and_excess() {
    use zeroize::Zeroizing;
    for name in [
        "PATH",
        "NOKO_PLUGIN_ID",
        "LD_PRELOAD",
        "NOKO_PLUGIN_AUTH_TOKEN",
    ] {
        assert!(
            stream::inject_grants(
                &mut CommandSpec::new("/usr/bin/true"),
                &[(name.into(), Zeroizing::new("value".into()))]
            )
            .is_err()
        );
    }
    let duplicate = vec![
        ("SECRET".into(), Zeroizing::new("a".into())),
        ("SECRET".into(), Zeroizing::new("b".into())),
    ];
    assert!(stream::inject_grants(&mut CommandSpec::new("/usr/bin/true"), &duplicate).is_err());
    let excess: Vec<_> = (0..33)
        .map(|i| (format!("VAR_{i}"), Zeroizing::new("v".into())))
        .collect();
    assert!(stream::inject_grants(&mut CommandSpec::new("/usr/bin/true"), &excess).is_err());
}

#[test]
fn stream_grants_reject_invalid_values_and_collisions() {
    use zeroize::Zeroizing;
    for value in [
        "x".repeat(64 * 1024 + 1),
        "a\0b".into(),
        "a\nb".into(),
        "a\rb".into(),
    ] {
        assert!(
            stream::inject_grants(
                &mut CommandSpec::new("/usr/bin/true"),
                &[("SECRET".into(), Zeroizing::new(value))]
            )
            .is_err()
        );
    }
    let mut command = CommandSpec::new("/usr/bin/true");
    command.env.push(("SECRET".into(), "existing".into()));
    assert!(
        stream::inject_grants(
            &mut command,
            &[("SECRET".into(), Zeroizing::new("value".into()))]
        )
        .is_err()
    );
    assert!(!crate::granted_environment_name_allowed("NOKO_ARBITRARY"));
}

#[test]
fn stream_framer_tracks_state_and_short_values() {
    use noko_procrun::StreamKind;
    use std::sync::{Arc, Mutex};
    let lines = Arc::new(Mutex::new(Vec::new()));
    let captured = lines.clone();
    let (state, callback) = stream::framer(
        stream::PluginStreamOutput {
            sink: Arc::new(move |line| {
                captured.lock().unwrap().push(line.to_vec());
                true
            }),
            max_line_bytes: 12,
        },
        vec![zeroize::Zeroizing::new(b"longsecret".to_vec())],
        CancellationToken::new(),
    );
    callback(StreamKind::Stdout, b"seven77\nlongsecret\n");
    callback(StreamKind::Stdout, b"1234567890123\nokay\n");
    callback(StreamKind::Stdout, b"1234567890123");
    let state = state.lock().unwrap();
    assert_eq!(
        *lines.lock().unwrap(),
        vec![
            b"seven77".to_vec(),
            b"[REDACTED]".to_vec(),
            b"okay".to_vec()
        ]
    );
    assert_eq!(state.delivered_lines, 3);
    assert_eq!(state.discarded_oversized_lines, 2);
    assert!(state.oversized);
    assert!(state.pending.is_empty());
    assert!(!state.sink_stopped);
}

/// Observable result of feeding chunks through the stdout framer.
#[derive(Debug, PartialEq, Eq)]
struct FramerOutcome {
    lines: Vec<Vec<u8>>,
    delivered: u64,
    discarded: u64,
    oversized: bool,
    pending: Vec<u8>,
    sink_stopped: bool,
}

fn run_framer(
    max_line_bytes: usize,
    secrets: &[&[u8]],
    chunks: &[&[u8]],
    stop_after: Option<usize>,
) -> FramerOutcome {
    use noko_procrun::StreamKind;
    use std::sync::{Arc, Mutex};
    use zeroize::Zeroizing;
    let lines = Arc::new(Mutex::new(Vec::new()));
    let captured = lines.clone();
    let (state, callback) = stream::framer(
        stream::PluginStreamOutput {
            sink: Arc::new(move |line| {
                let mut lines = captured.lock().unwrap();
                lines.push(line.to_vec());
                stop_after.is_none_or(|limit| lines.len() < limit)
            }),
            max_line_bytes,
        },
        secrets
            .iter()
            .map(|secret| Zeroizing::new(secret.to_vec()))
            .collect(),
        CancellationToken::new(),
    );
    for chunk in chunks {
        callback(StreamKind::Stdout, chunk);
    }
    let state = state.lock().unwrap();
    let lines = lines.lock().unwrap().clone();
    FramerOutcome {
        lines,
        delivered: state.delivered_lines,
        discarded: state.discarded_oversized_lines,
        oversized: state.oversized,
        pending: state.pending.to_vec(),
        sink_stopped: state.sink_stopped,
    }
}

fn split_every_way(input: &[u8]) -> Vec<Vec<&[u8]>> {
    let mut splits = vec![vec![input]];
    for at in 0..=input.len() {
        splits.push(vec![&input[..at], &input[at..]]);
    }
    splits.push(input.chunks(1).collect());
    splits
}

#[test]
fn stream_framer_line_limit_boundaries_are_exact() {
    for chunks in split_every_way(b"12345678\n") {
        let outcome = run_framer(8, &[], &chunks, None);
        assert_eq!(outcome.lines, vec![b"12345678".to_vec()]);
        assert_eq!((outcome.delivered, outcome.discarded), (1, 0));
        assert!(!outcome.oversized && outcome.pending.is_empty());
    }
    for chunks in split_every_way(b"123456789\nok\n") {
        let outcome = run_framer(8, &[], &chunks, None);
        assert_eq!(outcome.lines, vec![b"ok".to_vec()]);
        assert_eq!((outcome.delivered, outcome.discarded), (1, 1));
        assert!(!outcome.oversized && outcome.pending.is_empty());
    }
    // Exactly at the limit without a terminator stays pending, one more byte
    // discards the line and marks the tail oversized.
    let at_limit = run_framer(8, &[], &[b"1234", b"5678"], None);
    assert_eq!(at_limit.pending, b"12345678");
    assert_eq!((at_limit.delivered, at_limit.discarded), (0, 0));
    assert!(!at_limit.oversized);
    let over = run_framer(8, &[], &[b"1234", b"5678", b"9"], None);
    assert!(over.pending.is_empty() && over.oversized);
    assert_eq!((over.delivered, over.discarded), (0, 1));
    // More bytes of an oversized line neither re-count nor deliver.
    let more = run_framer(8, &[], &[b"123456789", b"abcdef", b"ghi\nnext\nz"], None);
    assert_eq!(more.lines, vec![b"next".to_vec()]);
    assert_eq!((more.delivered, more.discarded), (1, 1));
    assert_eq!(more.pending, b"z");
    assert!(!more.oversized);
    // Two oversized lines in one chunk count twice.
    let twice = run_framer(2, &[], &[b"abc\ndef\nxy\n"], None);
    assert_eq!(twice.lines, vec![b"xy".to_vec()]);
    assert_eq!((twice.delivered, twice.discarded), (1, 2));
}

#[test]
fn stream_framer_chunking_never_changes_the_result() {
    let input: &[u8] =
        b"alpha secret-one beta\n\nlong-line-over-the-limit-of-thirty-bytes\nsecret-two\n\xff\x00bin\nlast";
    let secrets: [&[u8]; 2] = [b"secret-one", b"secret-two"];
    let whole = run_framer(30, &secrets, &[input], None);
    assert_eq!(
        whole.lines,
        vec![
            b"alpha [REDACTED] beta".to_vec(),
            b"".to_vec(),
            b"[REDACTED]".to_vec(),
            b"\xff\x00bin".to_vec(),
        ]
    );
    assert_eq!((whole.delivered, whole.discarded), (4, 1));
    assert_eq!(whole.pending, b"last");
    for chunks in split_every_way(input) {
        assert_eq!(run_framer(30, &secrets, &chunks, None), whole);
    }
}

#[test]
fn stream_framer_redacts_secrets_split_across_chunks() {
    let secrets: [&[u8]; 1] = [b"s3cr3t-value"];
    for chunks in split_every_way(b"a s3cr3t-value b s3cr3t-value\n") {
        let outcome = run_framer(64, &secrets, &chunks, None);
        assert_eq!(outcome.lines, vec![b"a [REDACTED] b [REDACTED]".to_vec()]);
    }
    // A prefix of a secret that never completes passes through.
    let partial = run_framer(
        64,
        &secrets,
        &[b"s3cr3t-val", b"ue-not\n", b"s3cr3t-val\n"],
        None,
    );
    assert_eq!(
        partial.lines,
        vec![b"[REDACTED]-not".to_vec(), b"s3cr3t-val".to_vec()]
    );
}

#[test]
fn stream_framer_longest_match_and_overlaps() {
    // The longest secret starting at an offset wins regardless of order.
    for secrets in [[&b"abc"[..], &b"abcdef"[..]], [&b"abcdef"[..], &b"abc"[..]]] {
        let outcome = run_framer(64, &secrets, &[b"xabcdefabcz\n"], None);
        assert_eq!(outcome.lines, vec![b"x[REDACTED][REDACTED]z".to_vec()]);
    }
    // Matching restarts after the matched secret, never inside it.
    let outcome = run_framer(64, &[b"abcd", b"bcde"], &[b"abcde\n"], None);
    assert_eq!(outcome.lines, vec![b"[REDACTED]e".to_vec()]);
    let outcome = run_framer(64, &[b"aa"], &[b"aaa\naaaa\n"], None);
    assert_eq!(
        outcome.lines,
        vec![b"[REDACTED]a".to_vec(), b"[REDACTED][REDACTED]".to_vec()]
    );
    // Secrets at line start and end, and a line made of one secret.
    let outcome = run_framer(10, &[b"0123456789"], &[b"0123456789\n"], None);
    assert_eq!(outcome.lines, vec![b"[REDACTED]".to_vec()]);
    // The limit applies to the line before redaction.
    let outcome = run_framer(10, &[b"0123456789"], &[b"0123456789x\n"], None);
    assert!(outcome.lines.is_empty());
    assert_eq!(outcome.discarded, 1);
    // A secret holding a newline can never match across lines.
    let outcome = run_framer(64, &[b"ab\ncd"], &[b"ab\ncd\n"], None);
    assert_eq!(outcome.lines, vec![b"ab".to_vec(), b"cd".to_vec()]);
}

#[test]
fn stream_framer_without_secrets_or_with_empty_ones_passes_lines_through() {
    for secrets in [&[][..], &[&b""[..]][..], &[&b""[..], &b"zz"[..]][..]] {
        let outcome = run_framer(
            32,
            secrets,
            &[b"plain\n", b"\n", b"[REDACTED]\nq\xffz\n"],
            None,
        );
        assert_eq!(
            outcome.lines,
            vec![
                b"plain".to_vec(),
                b"".to_vec(),
                b"[REDACTED]".to_vec(),
                b"q\xffz".to_vec()
            ]
        );
        assert_eq!(outcome.delivered, 4);
        assert!(outcome.pending.is_empty());
    }
}

#[test]
fn stream_framer_stops_mid_chunk_and_wipes_pending() {
    use noko_procrun::StreamKind;
    use std::sync::{Arc, Mutex};
    let outcome = run_framer(32, &[], &[b"one\ntwo\nthree", b"four\n"], Some(2));
    assert_eq!(outcome.lines, vec![b"one".to_vec(), b"two".to_vec()]);
    assert_eq!(outcome.delivered, 2);
    assert!(outcome.sink_stopped);
    // Bytes after the stopping line, even in the same chunk, are ignored.
    assert!(outcome.pending.is_empty());
    // Partial content is held in the zeroizing buffer and wiped on delivery.
    let outcome = run_framer(32, &[], &[b"abc", b"def"], None);
    assert_eq!(outcome.pending, b"abcdef");
    let outcome = run_framer(32, &[], &[b"abc", b"def\n"], None);
    assert!(outcome.pending.is_empty());
    // Stopping cancels the child token and later stdout is ignored.
    let cancel = CancellationToken::new();
    let seen = Arc::new(Mutex::new(0usize));
    let counter = seen.clone();
    let (state, callback) = stream::framer(
        stream::PluginStreamOutput {
            sink: Arc::new(move |_| {
                *counter.lock().unwrap() += 1;
                false
            }),
            max_line_bytes: 8,
        },
        vec![zeroize::Zeroizing::new(b"secret".to_vec())],
        cancel.clone(),
    );
    callback(StreamKind::Stdout, b"secret\nmore\n");
    callback(StreamKind::Stdout, b"again\n");
    assert!(cancel.is_cancelled());
    assert_eq!(*seen.lock().unwrap(), 1);
    let state = state.lock().unwrap();
    assert_eq!(state.delivered_lines, 1);
    assert!(state.pending.is_empty());
}

#[tokio::test]
async fn streaming_run_validates_caps_and_reports_stops_and_discarded_tails() {
    use noko_procrun::StreamKind;
    use std::{future::Future, pin::Pin, sync::Arc};
    struct Runner(&'static [u8], bool);
    impl ProcessRunner for Runner {
        fn run<'a>(
            &'a self,
            spec: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            Box::pin(async move {
                (spec.on_chunk.unwrap())(StreamKind::Stdout, self.0);
                if self.1 {
                    Err(ProcrunError::Cancelled)
                } else {
                    Ok(RunResult::default())
                }
            })
        }
    }
    let prepared = || {
        let executable = PathBuf::from("/usr/bin/true");
        PreparedPluginLaunch {
            command: CommandSpec::new(&executable),
            bindings: vec![],
            executable_identity: path_info(&executable).unwrap().identity,
            executable,
            allow_api_url: false,
        }
    };
    let bearer = format!("noko_plg_{}", "a".repeat(43));
    for max_line_bytes in [0, 16 * 1024 * 1024 + 1] {
        let result = prepared()
            .run_streaming_with_plugin_environment(
                vec![],
                vec![],
                &bearer,
                stream::PluginStreamOutput {
                    sink: Arc::new(|_| true),
                    max_line_bytes,
                },
                &Runner(b"", true),
                CancellationToken::new(),
            )
            .await;
        assert!(matches!(result, Err(ProcrunError::InvalidCommand(_))));
    }
    let result = prepared()
        .run_streaming_with_plugin_environment(
            vec![],
            vec![],
            &bearer,
            stream::PluginStreamOutput {
                sink: Arc::new(|_| false),
                max_line_bytes: 8,
            },
            &Runner(b"stop\nignored\n", true),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert!(result.sink_stopped && result.signaled);
    assert_eq!(result.delivered_lines, 1);
    let lines = Arc::new(std::sync::Mutex::new(Vec::new()));
    let sink = lines.clone();
    let result = prepared()
        .run_streaming_with_plugin_environment(
            vec![],
            vec![("SHORT".into(), zeroize::Zeroizing::new("seven77".into()))],
            &bearer,
            stream::PluginStreamOutput {
                sink: Arc::new(move |line| {
                    sink.lock().unwrap().push(line.to_vec());
                    true
                }),
                max_line_bytes: 8,
            },
            &Runner(b"seven77\n", false),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(result.delivered_lines, 1);
    assert_eq!(*lines.lock().unwrap(), vec![b"seven77".to_vec()]);
    let tail = prepared()
        .run_streaming_with_plugin_environment(
            vec![],
            vec![],
            &bearer,
            stream::PluginStreamOutput {
                sink: Arc::new(|_| true),
                max_line_bytes: 8,
            },
            &Runner(b"123456789", false),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert!(tail.unterminated_tail);
    assert_eq!(tail.discarded_oversized_lines, 1);
    let cancel = CancellationToken::new();
    cancel.cancel();
    assert!(matches!(
        prepared()
            .run_streaming_with_plugin_environment(
                vec![],
                vec![],
                &bearer,
                stream::PluginStreamOutput {
                    sink: Arc::new(|_| true),
                    max_line_bytes: 8
                },
                &Runner(b"", true),
                cancel
            )
            .await,
        Err(ProcrunError::Cancelled)
    ));
}

#[cfg(target_os = "linux")]
#[tokio::test]
#[ignore = "requires native Linux Bubblewrap and authorized user namespaces"]
async fn bubblewrap_real_plugin_stream_redacts_grants() {
    use std::sync::{Arc, Mutex};
    let fixture = Fixture::new();
    let (_socket, _listener) = fixture.socket();
    let executable = Path::new("/usr/bin/printf");
    let mut command = CommandSpec::new(executable);
    command.args.push("%s\\n".into());
    command.args.push("synthetic-secret".into());
    let runner = noko_procrun::SystemProcessRunner;
    let prepared = prepare_plugin_launch(
        &fixture.policy,
        &fixture.host,
        command,
        PluginRootAccess::ReadOnly,
        path_info(executable).unwrap().identity,
        &runner,
        CancellationToken::new(),
    )
    .await
    .unwrap();
    let lines = Arc::new(Mutex::new(Vec::new()));
    let sink = lines.clone();
    let result = prepared
        .run_streaming_with_plugin_environment(
            vec![],
            vec![(
                "SECRET".into(),
                zeroize::Zeroizing::new("synthetic-secret".into()),
            )],
            &format!("noko_plg_{}", "a".repeat(43)),
            stream::PluginStreamOutput {
                sink: Arc::new(move |line| {
                    sink.lock().unwrap().push(line.to_vec());
                    true
                }),
                max_line_bytes: 1024,
            },
            &runner,
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(result.exit_code, 0);
    assert_eq!(result.delivered_lines, 1);
    assert_eq!(*lines.lock().unwrap(), vec![b"[REDACTED]".to_vec()]);
}
