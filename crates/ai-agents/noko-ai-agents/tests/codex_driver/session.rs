#![cfg(unix)]

use noko_ai_agents::{
    core::{
        AgentError, AgentEvent, AuthCoordinationPolicy, ChildEnvironment, CodexError, EnvMap,
        PermissionDecision, PermissionMode, PermissionPrompt, RetryPolicy, SessionConfig,
        TurnInput, Vendor,
    },
    driver::codex::CodexDriver,
    executor::{BoxFuture, ClientHandle, EventSink, Executor},
};
use std::{
    os::unix::fs::PermissionsExt,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

pub(super) struct Client;
impl ClientHandle for Client {
    fn request_permission(
        &self,
        _: CancellationToken,
        _: PermissionPrompt,
    ) -> BoxFuture<'_, PermissionDecision> {
        Box::pin(async { PermissionDecision::Cancelled })
    }
}
#[derive(Default)]
pub(super) struct Sink(Mutex<Vec<AgentEvent>>);
impl EventSink for Sink {
    fn emit(&self, event: AgentEvent) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async move {
            self.0.lock().unwrap().push(event);
            Ok(())
        })
    }
}

pub(super) fn fixture(mode: &str, ephemeral: bool) -> (tempfile::TempDir, SessionConfig) {
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("codex");
    std::fs::write(
        &script,
        r##"#!/bin/sh
printf '%s\n' "$$" > "$PID_FILE"
printf '%s\n' "$@" > "$ARGV"
IFS= read -r initialize || exit 10
case "$initialize" in *'"method":"initialize"'*) ;; *) exit 11;; esac
if [ "$MODE" = silent_start ]; then
  : > "$MARKER"
  while IFS= read -r ignored; do :; done
  exit 0
fi
if [ "$MODE" = mismatch ]; then
  printf '%s\n' '{"id":0,"result":{"codexHome":"/wrong/path"}}'
elif [ "$MODE" = homekept ] || [ "$MODE" = private ]; then
  printf '{"id":0,"result":{"codexHome":"%s"}}\n' "$CODEX_HOME"
else
  printf '%s\n' '{"id":0,"result":{}}'
fi
IFS= read -r initialized || exit 12
case "$initialized" in *'"method":"initialized"'*) ;; *) exit 13;; esac
IFS= read -r thread || exit 14
printf '%s\n' "$thread" >> "$LOG"
case "$thread" in *'"method":"thread/start"'*|*'"method":"thread/resume"'*) ;; *) exit 15;; esac
printf '%s\n' '{"id":1,"result":{"thread":{"id":"thread-1"}}}'
IFS= read -r turn || exit 16
printf '%s\n' "$turn" >> "$LOG"
case "$turn" in *'"method":"turn/start"'*) ;; *) exit 17;; esac
if [ "$MODE" = homekept ]; then
  printf '%s' '{"token":"changed"}' > "$CODEX_HOME/auth.json"
fi
if [ "$MODE" = crash ] && [ ! -e "$MARKER" ]; then
  : > "$MARKER"
  exit 18
fi
if [ "$MODE" = silent ]; then
  : > "$MARKER"
  while IFS= read -r ignored; do :; done
  exit 0
fi
printf '%s\n' '{"id":2,"result":{"turn":{"id":"turn-1"}}}'
if [ "$MODE" = steer ]; then
  IFS= read -r steer1 || exit 30
  printf '%s\n' "$steer1" >> "$LOG"
  printf '%s\n' '{"id":3,"result":{"turnId":"turn-1"}}'
  while [ ! -e "$RELEASE" ]; do /bin/sleep 0.01; done
  /bin/rm "$RELEASE"
  printf '%s\n' '{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"completed"}}}'
  IFS= read -r turn2 || exit 31
  printf '%s\n' "$turn2" >> "$LOG"
  printf '%s\n' '{"id":4,"result":{"turn":{"id":"turn-2"}}}'
  IFS= read -r steer2 || exit 32
  printf '%s\n' "$steer2" >> "$LOG"
  printf '%s\n' '{"id":5,"result":{"turnId":"turn-2"}}'
  while [ ! -e "$RELEASE" ]; do /bin/sleep 0.01; done
  /bin/rm "$RELEASE"
  printf '%s\n' '{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-2","status":"completed"}}}'
  while IFS= read -r ignored; do :; done
  exit 0
fi
if [ "$MODE" = eof ]; then
  exec 1>&-
  while IFS= read -r ignored; do :; done
  exit 0
fi
if [ "$MODE" = interrupt_ok ]; then
  : > "$MARKER"
  IFS= read -r interrupt || exit 19
  printf '%s\n' "$interrupt" >> "$LOG"
  printf '%s\n' '{"id":3,"result":{}}'
  printf '%s\n' '{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"interrupted"}}}'
  IFS= read -r turn2 || exit 21
  printf '%s\n' "$turn2" >> "$LOG"
  printf '%s\n' '{"id":4,"result":{"turn":{"id":"turn-2"}}}'
  printf '%s\n' '{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-2","status":"completed"}}}'
  while IFS= read -r ignored; do :; done
  exit 0
fi
if [ "$MODE" = approval ]; then
  printf '%s\n' '{"id":42,"method":"item/commandExecution/requestApproval","params":{"itemId":"command-1","reason":"Run command"}}'
  IFS= read -r approval || exit 20
  printf '%s\n' "$approval" >> "$LOG"
fi
if [ "$MODE" = stderr_overflow ]; then
  /usr/bin/head -c 16777217 /dev/zero | /usr/bin/tr '\000' x >&2
  while IFS= read -r ignored; do :; done
  exit 0
fi
if [ "$MODE" = mapper ]; then
  printf '%s\n' '{"method":"item/started","params":{"item":{"id":"c1","type":"commandExecution","command":"test"}}}'
  printf '%s' '{"method":"item/commandExecution/outputDelta","params":{"itemId":"c1","delta":"'
  /usr/bin/head -c 65537 /dev/zero | /usr/bin/tr '\000' x
  printf '%s\n' '"}}'
  printf '%s\n' '{"method":"item/commandExecution/outputDelta","params":{"itemId":"c1","delta":"extra"}}'
  printf '%s\n' '{"method":"item/reasoning/summaryTextDelta","params":{"itemId":"r1","delta":"part"}}'
  printf '%s\n' '{"method":"item/completed","params":{"item":{"id":"r1","type":"reasoning","summary":["suppressed"]}}}'
  printf '%s\n' '{"method":"item/completed","params":{"item":{"id":"r2","type":"reasoning","summary":["visible"]}}}'
fi
if [ "$MODE" = overflow ]; then
  /bin/sleep 60 </dev/null >/dev/null 2>&1 &
  echo $! > "$GRANDCHILD"
  : > "$MARKER"
  while [ ! -e "$RELEASE" ]; do /bin/sleep 0.01; done
  /usr/bin/head -c 33554433 /dev/zero | /usr/bin/tr '\000' x
  while IFS= read -r ignored; do :; done
  exit 0
fi
if [ "$MODE" = silent_after_start ]; then
  : > "$MARKER"
  IFS= read -r interrupt || exit 19
  printf '%s\n' "$interrupt" >> "$LOG"
  while IFS= read -r ignored; do :; done
  exit 0
fi
if [ "$MODE" = failed ]; then
  printf '%s\n' '{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"failed"}}}'
  while IFS= read -r ignored; do :; done
  exit 0
fi
if [ "$MODE" = unrelated ]; then
  printf '%s\n' '{"method":"turn/completed","params":{"threadId":"other-thread","turn":{"id":"turn-1","status":"completed"}}}'
  printf '%s\n' '{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"other-turn","status":"completed"}}}'
fi
printf '%s\n' '{"method":"item/agentMessage/delta","params":{"delta":"hello"}}'
if [ "$MODE" = usage ]; then
  printf '%s\n' '{"method":"thread/tokenUsage/updated","params":{"tokenUsage":{"total":{"inputTokens":7,"outputTokens":3,"totalTokens":10}}}}'
fi
printf '%s\n' '{"method":"turn/completed","params":{"turn":{"id":"turn-1","status":"completed"}}}'
while IFS= read -r ignored; do :; done
"##,
    )
    .unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut env = EnvMap::new();
    env.insert("MODE".into(), mode.into());
    env.insert(
        "ARGV".into(),
        dir.path().join("argv").to_string_lossy().into_owned(),
    );
    env.insert(
        "PID_FILE".into(),
        dir.path().join("pid").to_string_lossy().into_owned(),
    );
    env.insert(
        "MARKER".into(),
        dir.path().join("marker").to_string_lossy().into_owned(),
    );
    env.insert(
        "LOG".into(),
        dir.path().join("wire").to_string_lossy().into_owned(),
    );
    env.insert(
        "GRANDCHILD".into(),
        dir.path().join("grandchild").to_string_lossy().into_owned(),
    );
    env.insert(
        "RELEASE".into(),
        dir.path().join("release").to_string_lossy().into_owned(),
    );
    let config = SessionConfig {
        vendor: Vendor::Codex,
        protocol_version: "1.0".into(),
        model: None,
        system_prompt: None,
        working_dir: None,
        executable: Some(script.to_string_lossy().into_owned()),
        arguments: if ephemeral {
            vec!["--ephemeral".into()]
        } else {
            vec![]
        },
        env,
        extra_env: ChildEnvironment::new(),
        base_url: None,
        provider_name: None,
        api_key_env: None,
        effort: None,
        web_search: false,
        tool_policy_preset: None,
        permissions: PermissionMode::None,
        mcp_servers: vec![],
        vendor_session_id: None,
        session_reuse: false,
        retry: RetryPolicy {
            max_attempts: 1,
            initial_delay_ms: 0,
            max_delay_ms: 0,
        },
        cursor_api: None,
        codex_auth_coordination: AuthCoordinationPolicy::default(),
    };
    (dir, config)
}
pub(super) fn input() -> TurnInput {
    TurnInput {
        prompt: "question".into(),
        images: vec![],
        output_schema: None,
        model_override: None,
        effort_override: None,
    }
}

#[derive(Default)]
struct ApprovingClient(Mutex<Vec<(String, String)>>);
impl ClientHandle for ApprovingClient {
    fn request_permission(
        &self,
        _: CancellationToken,
        prompt: PermissionPrompt,
    ) -> BoxFuture<'_, PermissionDecision> {
        self.0
            .lock()
            .unwrap()
            .push((prompt.tool_call_id, prompt.title));
        Box::pin(async { PermissionDecision::Selected("allow".into()) })
    }
}

#[tokio::test]
async fn session_dispatches_approval_and_none_never_accepts() {
    for (mode, expected, calls) in [
        (PermissionMode::Ask, "accept", 1),
        (PermissionMode::None, "denied", 0),
    ] {
        let (dir, mut config) = fixture("approval", false);
        config.permissions = mode;
        let client = Arc::new(ApprovingClient::default());
        let driver = CodexDriver::new(Arc::new(noko_clock::SystemClock));
        let mut session = driver.open_session(config, client.clone()).await.unwrap();
        let result = tokio::time::timeout(
            Duration::from_secs(5),
            session.prompt(CancellationToken::new(), input(), &Sink::default()),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(result.stop_reason, "end_turn");
        {
            let prompts = client.0.lock().unwrap();
            assert_eq!(prompts.len(), calls);
            if mode == PermissionMode::Ask {
                assert_eq!(prompts[0], ("command-1".into(), "Run command".into()));
            }
        }
        let wire = std::fs::read_to_string(dir.path().join("wire")).unwrap();
        let response: serde_json::Value =
            serde_json::from_str(wire.lines().last().unwrap()).unwrap();
        assert_eq!(response["id"], 42);
        assert_eq!(response["result"]["decision"], expected);
        tokio::time::timeout(Duration::from_secs(6), session.close())
            .await
            .unwrap()
            .unwrap();
    }
}

#[tokio::test]
async fn oversized_stdout_fails_closed_and_reaps_session() {
    let (dir, config) = fixture("overflow", false);
    let driver = CodexDriver::new(Arc::new(noko_clock::SystemClock));
    let mut session = driver.open_session(config, Arc::new(Client)).await.unwrap();
    let grandchild = dir.path().join("grandchild");
    let _guard = GrandchildGuard(grandchild.clone());
    let marker = dir.path().join("marker");
    let release = dir.path().join("release");
    let signal = tokio::spawn(async move {
        tokio::time::timeout(Duration::from_secs(5), async {
            while !marker.exists() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
        let child = std::fs::read_to_string(grandchild).unwrap();
        assert!(
            std::process::Command::new("/bin/kill")
                .args(["-0", child.trim()])
                .status()
                .unwrap()
                .success()
        );
        std::fs::write(release, b"go").unwrap();
    });
    let result = tokio::time::timeout(
        Duration::from_secs(15),
        session.prompt(CancellationToken::new(), input(), &Sink::default()),
    )
    .await
    .unwrap();
    signal.await.unwrap();
    assert!(matches!(
        result,
        Err(AgentError::Transport { code: -32012, .. })
    ));
    assert_reaped(dir.path());
    let pid: i32 = std::fs::read_to_string(dir.path().join("pid"))
        .unwrap()
        .trim()
        .parse()
        .unwrap();
    let group = rustix::process::Pid::from_raw(pid).unwrap();
    let child = std::fs::read_to_string(dir.path().join("grandchild")).unwrap();
    tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            match rustix::process::test_kill_process_group(group) {
                Err(rustix::io::Errno::SRCH)
                    if !std::process::Command::new("/bin/kill")
                        .args(["-0", child.trim()])
                        .status()
                        .unwrap()
                        .success() =>
                {
                    break;
                }
                Err(rustix::io::Errno::SRCH) => tokio::time::sleep(Duration::from_millis(10)).await,
                Ok(()) => tokio::time::sleep(Duration::from_millis(10)).await,
                #[cfg(target_os = "macos")]
                Err(rustix::io::Errno::PERM) => tokio::time::sleep(Duration::from_millis(10)).await,
                Err(error) => panic!("unexpected process group check error: {error}"),
            }
        }
    })
    .await
    .expect("overflow process group must be gone");
    tokio::time::timeout(Duration::from_secs(6), session.close())
        .await
        .unwrap()
        .unwrap();
}

#[tokio::test]
async fn handshake_prompt_and_close() {
    let (dir, config) = fixture("normal", false);
    let driver = CodexDriver::new(Arc::new(noko_clock::SystemClock));
    let mut session = tokio::time::timeout(
        Duration::from_secs(5),
        driver.open_session(config, Arc::new(Client)),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(session.vendor_session_id(), Some("thread-1"));
    let sink = Sink::default();
    let result = tokio::time::timeout(
        Duration::from_secs(5),
        session.prompt(CancellationToken::new(), input(), &sink),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(result.stop_reason, "end_turn");
    assert!(
        sink.0
            .lock()
            .unwrap()
            .iter()
            .any(|event| matches!(event, AgentEvent::TextDelta(text) if text == "hello"))
    );
    tokio::time::timeout(Duration::from_secs(6), session.close())
        .await
        .unwrap()
        .unwrap();
    let wire = std::fs::read_to_string(dir.path().join("wire")).unwrap();
    assert!(wire.contains("thread/start"));
    assert!(wire.contains("turn/start"));
}

#[tokio::test]
async fn crashed_session_resumes_but_ephemeral_session_stays_dead() {
    for ephemeral in [false, true] {
        let (dir, config) = fixture("crash", ephemeral);
        let driver = CodexDriver::new(Arc::new(noko_clock::SystemClock));
        let mut session = tokio::time::timeout(
            Duration::from_secs(5),
            driver.open_session(config, Arc::new(Client)),
        )
        .await
        .unwrap()
        .unwrap();
        let sink = Sink::default();
        let first = tokio::time::timeout(
            Duration::from_secs(5),
            session.prompt(CancellationToken::new(), input(), &sink),
        )
        .await
        .unwrap();
        assert!(matches!(
            first,
            Err(AgentError::Transport { code: -32012, .. })
        ));
        let second = tokio::time::timeout(
            Duration::from_secs(5),
            session.prompt(CancellationToken::new(), input(), &sink),
        )
        .await
        .unwrap();
        if ephemeral {
            assert!(matches!(
                second,
                Err(AgentError::Codex(CodexError::EphemeralDead))
            ));
        } else {
            assert_eq!(second.unwrap().stop_reason, "end_turn");
        }
        tokio::time::timeout(Duration::from_secs(6), session.close())
            .await
            .unwrap()
            .unwrap();
        let wire = std::fs::read_to_string(dir.path().join("wire")).unwrap();
        assert_eq!(wire.contains("thread/resume"), !ephemeral);
    }
}

#[tokio::test]
async fn cancellation_during_silent_turn_start_reaps_child() {
    let (dir, config) = fixture("silent", false);
    let driver = CodexDriver::new(Arc::new(noko_clock::SystemClock));
    let mut session = driver.open_session(config, Arc::new(Client)).await.unwrap();
    let cancel = CancellationToken::new();
    let signal = cancel.clone();
    let marker = dir.path().join("marker");
    let cancel_task = tokio::spawn(async move {
        tokio::time::timeout(Duration::from_secs(5), async {
            while !marker.exists() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
        signal.cancel();
    });
    let sink = Sink::default();
    let result = tokio::time::timeout(
        Duration::from_secs(6),
        session.prompt(cancel, input(), &sink),
    )
    .await
    .unwrap();
    cancel_task.await.unwrap();
    assert!(matches!(result, Err(AgentError::Cancelled)));
    let pid = std::fs::read_to_string(dir.path().join("pid")).unwrap();
    let status = std::process::Command::new("/bin/kill")
        .args(["-0", pid.trim()])
        .status()
        .unwrap();
    assert!(!status.success(), "silent app-server must be reaped");
    tokio::time::timeout(Duration::from_secs(6), session.close())
        .await
        .unwrap()
        .unwrap();
}

#[tokio::test]
async fn failed_turn_is_an_error() {
    let (_dir, config) = fixture("failed", false);
    let driver = CodexDriver::new(Arc::new(noko_clock::SystemClock));
    let mut session = driver.open_session(config, Arc::new(Client)).await.unwrap();
    let result = tokio::time::timeout(
        Duration::from_secs(5),
        session.prompt(CancellationToken::new(), input(), &Sink::default()),
    )
    .await
    .unwrap();
    assert!(matches!(
        result,
        Err(AgentError::Transport { code: -32012, .. })
    ));
    tokio::time::timeout(Duration::from_secs(6), session.close())
        .await
        .unwrap()
        .unwrap();
}

#[tokio::test]
async fn unrelated_completions_do_not_finish_the_turn() {
    let (_dir, config) = fixture("unrelated", false);
    let driver = CodexDriver::new(Arc::new(noko_clock::SystemClock));
    let mut session = driver.open_session(config, Arc::new(Client)).await.unwrap();
    let sink = Sink::default();
    let result = tokio::time::timeout(
        Duration::from_secs(5),
        session.prompt(CancellationToken::new(), input(), &sink),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(result.stop_reason, "end_turn");
    assert!(
        sink.0
            .lock()
            .unwrap()
            .iter()
            .any(|event| matches!(event, AgentEvent::TextDelta(text) if text == "hello"))
    );
    tokio::time::timeout(Duration::from_secs(6), session.close())
        .await
        .unwrap()
        .unwrap();
}

struct StartupClock {
    marker: std::path::PathBuf,
}
impl noko_clock::Clock for StartupClock {
    fn now(&self) -> noko_clock::InstantUtc {
        noko_clock::Clock::now(&noko_clock::SystemClock)
    }
    fn sleep(
        &self,
        duration: Duration,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + '_>> {
        if duration >= Duration::from_secs(10) {
            Box::pin(async move {
                let _ = tokio::time::timeout(Duration::from_secs(4), async {
                    while !self.marker.exists() {
                        tokio::time::sleep(Duration::from_millis(10)).await;
                    }
                })
                .await;
            })
        } else {
            Box::pin(tokio::time::sleep(duration))
        }
    }
    fn sleep_until(
        &self,
        deadline: noko_clock::InstantUtc,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + '_>> {
        let duration = deadline
            .signed_duration_since(self.now())
            .to_std()
            .unwrap_or_default();
        self.sleep(duration)
    }
}
fn assert_reaped(dir: &std::path::Path) {
    let pid = std::fs::read_to_string(dir.join("pid")).unwrap();
    let status = std::process::Command::new("/bin/kill")
        .args(["-0", pid.trim()])
        .status()
        .unwrap();
    assert!(!status.success(), "app-server must be reaped");
}
#[tokio::test]
async fn silent_initialize_times_out_and_reaps_child() {
    let (dir, config) = fixture("silent_start", false);
    let driver = CodexDriver::new(Arc::new(StartupClock {
        marker: dir.path().join("marker"),
    }));
    let result = tokio::time::timeout(
        Duration::from_secs(6),
        driver.open_session(config, Arc::new(Client)),
    )
    .await
    .unwrap();
    assert!(matches!(
        result,
        Err(AgentError::Transport { code: -32012, .. })
    ));
    assert!(dir.path().join("marker").exists());
    assert_reaped(dir.path());
}
#[tokio::test]
async fn cancellation_after_turn_start_reaps_silent_peer() {
    let (dir, config) = fixture("silent_after_start", false);
    let driver = CodexDriver::new(Arc::new(noko_clock::SystemClock));
    let mut session = driver.open_session(config, Arc::new(Client)).await.unwrap();
    let cancel = CancellationToken::new();
    let signal = cancel.clone();
    let marker = dir.path().join("marker");
    let task = tokio::spawn(async move {
        tokio::time::timeout(Duration::from_secs(5), async {
            while !marker.exists() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
        signal.cancel();
    });
    let sink = Sink::default();
    let result = tokio::time::timeout(
        Duration::from_secs(8),
        session.prompt(cancel, input(), &sink),
    )
    .await
    .unwrap();
    task.await.unwrap();
    assert!(matches!(result, Err(AgentError::Cancelled)));
    assert_reaped(dir.path());
    assert!(
        std::fs::read_to_string(dir.path().join("wire"))
            .unwrap()
            .contains("turn/interrupt")
    );
    tokio::time::timeout(Duration::from_secs(6), session.close())
        .await
        .unwrap()
        .unwrap();
}

struct PrivateProbe;
impl noko_ai_agents::executor::AclProbe for PrivateProbe {
    fn has_extended_acl(
        &self,
        _: std::os::fd::BorrowedFd<'_>,
    ) -> Result<bool, noko_fsafe::FsafeError> {
        Ok(false)
    }
    fn staging_parent_acl_safe(
        &self,
        _: std::os::fd::BorrowedFd<'_>,
    ) -> Result<bool, noko_fsafe::FsafeError> {
        Ok(true)
    }
}

#[tokio::test]
async fn close_surfaces_homekept_without_wrapping() {
    let (dir, mut config) = fixture("homekept", false);
    let shared = dir.path().join("shared");
    std::fs::create_dir(&shared).unwrap();
    std::fs::set_permissions(&shared, std::fs::Permissions::from_mode(0o700)).unwrap();
    let auth = shared.join("auth.json");
    std::fs::write(&auth, br#"{"token":"original"}"#).unwrap();
    std::fs::set_permissions(&auth, std::fs::Permissions::from_mode(0o600)).unwrap();
    config
        .env
        .insert("HOME".into(), dir.path().to_string_lossy().into_owned());
    config
        .env
        .insert("CODEX_HOME".into(), shared.to_string_lossy().into_owned());
    config.arguments.push("--ignore-user-config".into());
    config.codex_auth_coordination = AuthCoordinationPolicy::SharedWriterUnverified;
    let driver = CodexDriver::with_hooks(
        Arc::new(noko_clock::SystemClock),
        Arc::new(PrivateProbe),
        Arc::new(noko_ai_agents::driver::codex::homeauth::NoopHomeAuthHooks),
    );
    let mut session = driver.open_session(config, Arc::new(Client)).await.unwrap();
    session
        .prompt(CancellationToken::new(), input(), &Sink::default())
        .await
        .unwrap();
    let error = session.close().await.unwrap_err();
    match error {
        AgentError::Codex(CodexError::HomeKept { dir, reason }) => {
            assert_eq!(
                reason,
                noko_ai_agents::core::HomeKeptReason::CoordinationUnavailable
            );
            assert!(dir.exists());
        }
        other => panic!("unexpected close error: {other}"),
    }
    assert_eq!(std::fs::read(auth).unwrap(), br#"{"token":"original"}"#);
    assert!(!shared.join(".noko-auth.lock").exists());
}

struct GrandchildGuard(std::path::PathBuf);
impl Drop for GrandchildGuard {
    fn drop(&mut self) {
        if let Ok(pid) = std::fs::read_to_string(&self.0) {
            let _ = std::process::Command::new("/bin/kill")
                .args(["-9", pid.trim()])
                .status();
        }
    }
}

#[tokio::test]
async fn isolated_home_mismatch_fails_and_cleans_up() {
    let (dir, mut config) = fixture("mismatch", false);
    let shared = dir.path().join("shared");
    std::fs::create_dir(&shared).unwrap();
    std::fs::set_permissions(&shared, std::fs::Permissions::from_mode(0o700)).unwrap();
    let auth = shared.join("auth.json");
    std::fs::write(&auth, br#"{"token":"original"}"#).unwrap();
    std::fs::set_permissions(&auth, std::fs::Permissions::from_mode(0o600)).unwrap();
    config
        .env
        .insert("HOME".into(), dir.path().to_string_lossy().into_owned());
    config
        .env
        .insert("CODEX_HOME".into(), shared.to_string_lossy().into_owned());
    config.arguments.push("--ignore-user-config".into());
    let driver = CodexDriver::with_hooks(
        Arc::new(noko_clock::SystemClock),
        Arc::new(PrivateProbe),
        Arc::new(noko_ai_agents::driver::codex::homeauth::NoopHomeAuthHooks),
    );
    let result = tokio::time::timeout(
        Duration::from_secs(8),
        driver.open_session(config, Arc::new(Client)),
    )
    .await
    .unwrap();
    assert!(matches!(
        result,
        Err(AgentError::Transport { code: -32012, .. })
    ));
    assert_reaped(dir.path());
    assert!(!std::fs::read_dir(dir.path()).unwrap().any(|entry| {
        entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with(".noko-codex-container-")
    }));
    assert_eq!(std::fs::read(auth).unwrap(), br#"{"token":"original"}"#);
}

#[tokio::test]
async fn mapper_stream_caps_command_output_and_deduplicates_reasoning() {
    let (_dir, config) = fixture("mapper", false);
    let driver = CodexDriver::new(Arc::new(noko_clock::SystemClock));
    let mut session = driver.open_session(config, Arc::new(Client)).await.unwrap();
    let sink = Sink::default();
    tokio::time::timeout(
        Duration::from_secs(8),
        session.prompt(CancellationToken::new(), input(), &sink),
    )
    .await
    .unwrap()
    .unwrap();
    {
        let events = sink.0.lock().unwrap();
        let outputs: Vec<_> = events
            .iter()
            .filter_map(|event| match event {
                AgentEvent::ToolCall {
                    id,
                    output: Some(serde_json::Value::String(s)),
                    ..
                } if id == "c1" => Some(s),
                _ => None,
            })
            .collect();
        assert_eq!(outputs.len(), 1);
        assert_eq!(outputs[0].len(), 65536);
        let thinking: Vec<_> = events
            .iter()
            .filter_map(|event| match event {
                AgentEvent::ThinkingDelta(text) => Some(text.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(thinking, vec!["part", "visible"]);
    }
    session.close().await.unwrap();
}

#[tokio::test]
async fn session_stderr_overflow_fails_and_reaps() {
    let (dir, config) = fixture("stderr_overflow", false);
    let driver = CodexDriver::new(Arc::new(noko_clock::SystemClock));
    let mut session = driver.open_session(config, Arc::new(Client)).await.unwrap();
    let result = tokio::time::timeout(
        Duration::from_secs(15),
        session.prompt(CancellationToken::new(), input(), &Sink::default()),
    )
    .await
    .unwrap();
    assert!(matches!(
        result,
        Err(AgentError::Transport { code: -32012, .. })
    ));
    assert_reaped(dir.path());
    session.close().await.unwrap();
}

fn private_config(dir: &std::path::Path, config: &mut SessionConfig, auth_present: bool) {
    config
        .env
        .insert("HOME".into(), dir.to_string_lossy().into_owned());
    let shared = dir.join("shared");
    std::fs::create_dir(&shared).unwrap();
    std::fs::set_permissions(&shared, std::fs::Permissions::from_mode(0o700)).unwrap();
    if auth_present {
        let auth = shared.join("auth.json");
        std::fs::write(&auth, br#"{"token":"original"}"#).unwrap();
        std::fs::set_permissions(&auth, std::fs::Permissions::from_mode(0o600)).unwrap();
    }
    config
        .env
        .insert("CODEX_HOME".into(), shared.to_string_lossy().into_owned());
}

fn test_driver() -> CodexDriver {
    CodexDriver::with_hooks(
        Arc::new(noko_clock::SystemClock),
        Arc::new(PrivateProbe),
        Arc::new(noko_ai_agents::driver::codex::homeauth::NoopHomeAuthHooks),
    )
}

#[tokio::test]
async fn tool_policy_keeps_web_search_mcp_disabled() {
    use noko_ai_agents::core::{McpServer, ToolPolicyPreset};
    for preset in [ToolPolicyPreset::WebSearch, ToolPolicyPreset::NoTools] {
        let (dir, mut config) = fixture("private", false);
        private_config(dir.path(), &mut config, true);
        config.tool_policy_preset = Some(preset);
        config.mcp_servers.push(McpServer {
            name: "example".into(),
            server_type: Some("stdio".into()),
            command: "/bin/true".into(),
            args: vec![],
            env: ChildEnvironment::new(),
        });
        let mut session = test_driver()
            .open_session(config, Arc::new(Client))
            .await
            .unwrap();
        let argv = std::fs::read_to_string(dir.path().join("argv")).unwrap();
        if preset == ToolPolicyPreset::WebSearch {
            assert!(argv.contains("mcp_servers={} ".trim()));
            assert!(!argv.contains("mcp_servers.example."));
        } else {
            assert!(!argv.contains("mcp_servers={}"));
            assert!(argv.contains("mcp_servers.example.command="));
        }
        session.close().await.unwrap();
    }
}

#[tokio::test]
async fn resolved_provider_selects_model_and_optional_auth() {
    for (argument, expected) in [(None, "custom"), (Some("explicit"), "explicit")] {
        let (dir, mut config) = fixture("normal", false);
        config.base_url = Some("https://example.com/v1".into());
        if let Some(model) = argument {
            config.arguments.extend(["-m".into(), model.into()]);
        }
        let mut session = test_driver()
            .open_session(config, Arc::new(Client))
            .await
            .unwrap();
        let wire = std::fs::read_to_string(dir.path().join("wire")).unwrap();
        let thread: serde_json::Value = serde_json::from_str(wire.lines().next().unwrap()).unwrap();
        assert_eq!(thread["params"]["model"], expected);
        session.close().await.unwrap();
    }
    for custom in [true, false] {
        let (dir, mut config) = fixture("private", false);
        private_config(dir.path(), &mut config, false);
        config.arguments.push("--ignore-user-config".into());
        if custom {
            config.provider_name = Some("openrouter".into());
        }
        let result = test_driver().open_session(config, Arc::new(Client)).await;
        if custom {
            let Ok(mut session) = result else {
                panic!("custom provider should not require auth.json");
            };
            session.close().await.unwrap();
        } else {
            assert!(matches!(
                result,
                Err(AgentError::Codex(CodexError::AuthFileNotFound(_)))
            ));
        }
    }
}

#[tokio::test]
async fn closed_stdout_while_child_alive_fails_and_reaps() {
    let (dir, config) = fixture("eof", false);
    let mut session = test_driver()
        .open_session(config, Arc::new(Client))
        .await
        .unwrap();
    let result = tokio::time::timeout(
        Duration::from_secs(8),
        session.prompt(CancellationToken::new(), input(), &Sink::default()),
    )
    .await
    .unwrap();
    assert!(matches!(
        result,
        Err(AgentError::Transport { code: -32012, .. })
    ));
    assert_reaped(dir.path());
    session.close().await.unwrap();
}

#[tokio::test]
async fn ephemeral_session_survives_successful_interrupt() {
    let (dir, config) = fixture("interrupt_ok", true);
    let mut session = test_driver()
        .open_session(config, Arc::new(Client))
        .await
        .unwrap();
    let pid = std::fs::read_to_string(dir.path().join("pid")).unwrap();
    let cancel = CancellationToken::new();
    let signal = cancel.clone();
    let marker = dir.path().join("marker");
    let task = tokio::spawn(async move {
        tokio::time::timeout(Duration::from_secs(5), async {
            while !marker.exists() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
        signal.cancel();
    });
    let result = tokio::time::timeout(
        Duration::from_secs(8),
        session.prompt(cancel, input(), &Sink::default()),
    )
    .await
    .unwrap();
    task.await.unwrap();
    assert!(matches!(result, Err(AgentError::Cancelled)));
    assert_eq!(
        std::fs::read_to_string(dir.path().join("pid")).unwrap(),
        pid
    );
    let second = tokio::time::timeout(
        Duration::from_secs(8),
        session.prompt(CancellationToken::new(), input(), &Sink::default()),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(second.stop_reason, "end_turn");
    assert_eq!(
        std::fs::read_to_string(dir.path().join("pid")).unwrap(),
        pid
    );
    session.close().await.unwrap();
}
