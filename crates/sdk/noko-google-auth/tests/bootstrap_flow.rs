use noko_google_auth::{
    bootstrap::{Bootstrap, BootstrapMiddleware},
    env::ProfileName,
    gcloud::{ProcessError, ProcessOutput, ProcessRunner},
    product::GoogleProduct,
    storage::{PrivateStorage, StorageError},
};
use noko_tool_kit::{EnvMap, RunResult, Runner};
use std::{
    collections::BTreeMap,
    future::Future,
    path::{Path, PathBuf},
    pin::Pin,
    sync::Mutex,
};
use tokio::io::AsyncRead;
use tokio_util::sync::CancellationToken;

struct Store(Mutex<BTreeMap<PathBuf, Vec<u8>>>);
impl PrivateStorage for Store {
    fn read(&self, p: &Path) -> Result<Vec<u8>, StorageError> {
        self.0
            .lock()
            .unwrap()
            .get(p)
            .cloned()
            .ok_or(StorageError::NotFound)
    }
    fn write(&self, p: &Path, data: &[u8]) -> Result<(), StorageError> {
        self.0.lock().unwrap().insert(p.into(), data.into());
        Ok(())
    }
    fn delete(&self, p: &Path) -> Result<(), StorageError> {
        self.0
            .lock()
            .unwrap()
            .remove(p)
            .map(|_| ())
            .ok_or(StorageError::NotFound)
    }
}
struct Process(Mutex<Vec<(Vec<String>, PathBuf)>>);
impl ProcessRunner for Process {
    fn run<'a>(
        &'a self,
        args: &'a [String],
        _: &'a EnvMap,
        dir: &'a Path,
        _: bool,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<ProcessOutput, ProcessError>> + Send + 'a>> {
        Box::pin(async move {
            self.0.lock().unwrap().push((args.to_vec(), dir.into()));
            Ok(ProcessOutput {
                stdout: b"test-token".to_vec(),
                exit_code: 0,
            })
        })
    }
}
struct Next {
    exit: i32,
    captured: Mutex<Option<EnvMap>>,
}
impl Runner for Next {
    fn run<'a>(
        &'a self,
        _: CancellationToken,
        _: &'a [String],
        env: &'a EnvMap,
        _: Option<&'a mut (dyn AsyncRead + Unpin + Send)>,
    ) -> Pin<Box<dyn Future<Output = RunResult> + Send + 'a>> {
        Box::pin(async move {
            *self.captured.lock().unwrap() = Some(env.clone());
            RunResult {
                stdout: vec![],
                stderr: vec![],
                exit_code: self.exit,
            }
        })
    }
}
fn middleware(exit: i32) -> BootstrapMiddleware<Store, Process, Next> {
    let mut files = BTreeMap::new();
    files.insert(
        PathBuf::from("/profiles/dev/provider.json"),
        br#"{"provider":"gcloud","scopes":[]}"#.to_vec(),
    );
    BootstrapMiddleware {
        bootstrap: Bootstrap {
            product: GoogleProduct::Gmail,
            role: "reader".into(),
            profile: ProfileName::parse("dev").unwrap(),
            profile_dir: "/profiles/dev".into(),
            storage: Store(Mutex::new(files)),
            process: Process(Mutex::new(vec![])),
        },
        next: Next {
            exit,
            captured: Mutex::new(None),
        },
    }
}
fn args(values: &[&str]) -> Vec<String> {
    values.iter().map(|v| (*v).to_owned()).collect()
}
#[tokio::test]
async fn bound_command_injects_token_and_uses_isolated_profile() {
    let middleware = middleware(0);
    let result = middleware
        .run(
            CancellationToken::new(),
            &args(&["mail", "list", "--profile", "dev"]),
            &EnvMap::new(),
            None,
        )
        .await;
    assert_eq!(result.exit_code, 0);
    let env = middleware.next.captured.lock().unwrap();
    assert_eq!(
        env.as_ref()
            .unwrap()
            .get("NOKO_GMAIL_CREDENTIAL_DEV_ACCESS_TOKEN")
            .map(String::as_str),
        Some("test-token")
    );
    let calls = middleware.bootstrap.process.0.lock().unwrap();
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0].1, Path::new("/profiles/dev"));
}
#[tokio::test]
async fn native_login_removes_binding_only_on_downstream_success() {
    for code in [0, 1] {
        let middleware = middleware(code);
        let result = middleware
            .run(
                CancellationToken::new(),
                &args(&["auth", "login"]),
                &EnvMap::new(),
                None,
            )
            .await;
        assert_eq!(result.exit_code, code);
        assert_eq!(
            middleware
                .bootstrap
                .storage
                .0
                .lock()
                .unwrap()
                .contains_key(Path::new("/profiles/dev/provider.json")),
            code != 0
        );
        assert_eq!(
            middleware.bootstrap.storage.0.lock().unwrap().len(),
            usize::from(code != 0)
        );
        assert!(middleware.bootstrap.process.0.lock().unwrap().is_empty());
    }
}

#[tokio::test]
async fn stored_revoke_guards_precede_process_and_success_removes_binding() {
    use noko_google_auth::bootstrap::Preparation;
    let middleware = middleware(0);
    let env = EnvMap::new();
    for command in [
        args(&["auth", "revoke"]),
        args(&["auth", "revoke", "--profile", "dev"]),
        args(&[
            "auth",
            "revoke",
            "--profile",
            "dev",
            "--confirm-credential",
            "wrong",
        ]),
        args(&[
            "auth",
            "revoke",
            "--profile",
            "dev",
            "--credential",
            "dev",
            "--confirm-credential",
            "dev",
        ]),
    ] {
        assert!(
            middleware
                .bootstrap
                .prepare(&command, &env, CancellationToken::new())
                .await
                .is_err()
        );
    }
    assert!(middleware.bootstrap.process.0.lock().unwrap().is_empty());
    assert!(
        middleware
            .bootstrap
            .storage
            .0
            .lock()
            .unwrap()
            .contains_key(Path::new("/profiles/dev/provider.json"))
    );
    let command = args(&[
        "auth",
        "revoke",
        "--profile",
        "dev",
        "--confirm-credential",
        "dev",
    ]);
    assert!(matches!(
        middleware
            .bootstrap
            .prepare(&command, &env, CancellationToken::new())
            .await,
        Ok(Preparation::Handled(_))
    ));
    let files = middleware.bootstrap.storage.0.lock().unwrap();
    assert!(files.is_empty());
    let calls = middleware.bootstrap.process.0.lock().unwrap();
    assert_eq!(calls.len(), 1);
    assert_eq!(
        calls[0].0,
        args(&["auth", "application-default", "revoke", "--quiet"])
    );
    assert_eq!(calls[0].1, Path::new("/profiles/dev"));
}
#[tokio::test]
async fn service_registration_help_is_handled_before_profile_flags() {
    use noko_google_auth::bootstrap::Preparation;
    let mut middleware = middleware(0);
    middleware.bootstrap.product = GoogleProduct::Service;
    let result = middleware
        .bootstrap
        .prepare(
            &args(&["clients", "register", "--profile", "--help"]),
            &EnvMap::new(),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert!(matches!(result, Preparation::Handled(_)));
    assert!(middleware.bootstrap.process.0.lock().unwrap().is_empty());
}

#[tokio::test]
async fn legacy_gateway_state_binding_is_ignored() {
    use noko_google_auth::bootstrap::Preparation;
    let mut env = EnvMap::new();
    env.insert("XDG_STATE_HOME".into(), "/state".into());
    let old = Path::new("/state/gmail-gateway/providers/reader/dev/provider.json");
    for command in [
        args(&["auth", "status"]),
        args(&["mail", "list"]),
        args(&[
            "auth",
            "revoke",
            "--profile",
            "dev",
            "--confirm-credential",
            "dev",
        ]),
    ] {
        let middleware = middleware(0);
        {
            let mut files = middleware.bootstrap.storage.0.lock().unwrap();
            files.clear();
            files.insert(old.into(), br#"{"provider":"gcloud","scopes":[]}"#.to_vec());
        }
        let result = middleware
            .bootstrap
            .prepare(&command, &env, CancellationToken::new())
            .await
            .unwrap();
        assert!(matches!(result, Preparation::Invoke { .. }));
        assert!(middleware.bootstrap.process.0.lock().unwrap().is_empty());
        let files = middleware.bootstrap.storage.0.lock().unwrap();
        assert_eq!(files.keys().collect::<Vec<_>>(), [old]);
    }
}

#[tokio::test]
async fn legacy_gateway_client_and_callback_files_are_ignored() {
    use noko_google_auth::bootstrap::Preparation;
    let rejected = br#"{"OAUTH_REDIRECT_URI":"http://evil.example/"}"#;
    for (product, directory, canonical) in [
        (
            GoogleProduct::Gmail,
            "gmail-gateway",
            "NOKO_GMAIL_OAUTH_CLIENT_PATH",
        ),
        (
            GoogleProduct::Service,
            "google-service-gateway",
            "NOKO_GOOGLE_SERVICE_OAUTH_CLIENT_PATH",
        ),
    ] {
        let mut middleware = middleware(0);
        middleware.bootstrap.product = product;
        {
            let mut files = middleware.bootstrap.storage.0.lock().unwrap();
            for old in [directory, "google-service-gateway"] {
                files.insert(
                    format!("/config/{old}/oauth-client.json").into(),
                    b"client".to_vec(),
                );
                files.insert(
                    format!("/config/{old}/oauth-callback.json").into(),
                    rejected.to_vec(),
                );
            }
        }
        let mut env = EnvMap::new();
        env.insert("XDG_CONFIG_HOME".into(), "/config".into());
        // Reading any of the old callback files would reject this login.
        match middleware
            .bootstrap
            .prepare(&args(&["auth", "login"]), &env, CancellationToken::new())
            .await
            .unwrap()
        {
            Preparation::Invoke { env, .. } => assert!(!env.contains_key(canonical)),
            Preparation::Handled(_) => panic!("expected downstream invocation"),
        }
    }
}

#[tokio::test]
async fn legacy_gateway_callback_and_token_variables_are_ignored() {
    let middleware = middleware(0);
    let mut env = EnvMap::new();
    env.insert("GMAIL_GATEWAY_ACCESS_TOKEN".into(), "old".into());
    env.insert(
        "GMAIL_GATEWAY_OAUTH_REDIRECT_URI".into(),
        "http://evil.example/".into(),
    );
    env.insert("GMAIL_GATEWAY_OAUTH_LISTEN_HOST".into(), "localhost".into());
    env.insert("GMAIL_GATEWAY_OAUTH_LISTEN_PORT".into(), "0".into());
    for command in [args(&["auth", "login"]), args(&["mail", "list"])] {
        let result = middleware
            .bootstrap
            .prepare(&command, &env, CancellationToken::new())
            .await;
        assert!(result.is_ok(), "{command:?}");
    }
    // The old access token did not shadow the stored binding.
    assert_eq!(middleware.bootstrap.process.0.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn logout_uses_selected_isolated_environment_and_preserves_external_file() {
    let middleware = middleware(0);
    let mut env = EnvMap::new();
    env.insert(
        "GOOGLE_APPLICATION_CREDENTIALS".into(),
        "/external/credentials.json".into(),
    );
    env.insert(
        "CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE".into(),
        "/external/override.json".into(),
    );
    middleware
        .bootstrap
        .storage
        .0
        .lock()
        .unwrap()
        .insert("/external/credentials.json".into(), b"external".to_vec());
    middleware
        .bootstrap
        .storage
        .0
        .lock()
        .unwrap()
        .insert("/profiles/other/provider.json".into(), b"old".to_vec());
    let result = middleware
        .run(
            CancellationToken::new(),
            &args(&["auth", "logout", "--profile", "other"]),
            &env,
            None,
        )
        .await;
    assert_eq!(result.exit_code, 0);
    let captured = middleware.next.captured.lock().unwrap();
    let downstream = captured.as_ref().unwrap();
    assert_eq!(
        downstream.get("CLOUDSDK_CONFIG").map(String::as_str),
        Some("/profiles/other/gcloud")
    );
    assert!(!downstream.contains_key("GOOGLE_APPLICATION_CREDENTIALS"));
    assert!(!downstream.contains_key("CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE"));
    let files = middleware.bootstrap.storage.0.lock().unwrap();
    assert_eq!(
        files.get(Path::new("/external/credentials.json")).unwrap(),
        b"external"
    );
    assert!(!files.contains_key(Path::new("/profiles/other/provider.json")));
    assert!(files.contains_key(Path::new("/profiles/dev/provider.json")));
}

#[tokio::test]
async fn native_login_does_not_revive_a_legacy_gateway_binding() {
    use noko_google_auth::bootstrap::Preparation;
    let middleware = middleware(0);
    let mut env = EnvMap::new();
    env.insert("XDG_STATE_HOME".into(), "/state".into());
    let old = PathBuf::from("/state/gmail-gateway/providers/reader/dev/provider.json");
    middleware.bootstrap.storage.0.lock().unwrap().insert(
        old.clone(),
        br#"{"provider":"gcloud","scopes":[]}"#.to_vec(),
    );
    let result = middleware
        .run(
            CancellationToken::new(),
            &args(&["auth", "login"]),
            &env,
            None,
        )
        .await;
    assert_eq!(result.exit_code, 0);
    assert!(
        middleware
            .bootstrap
            .storage
            .0
            .lock()
            .unwrap()
            .contains_key(&old)
    );
    let next = middleware
        .bootstrap
        .prepare(&args(&["auth", "status"]), &env, CancellationToken::new())
        .await
        .unwrap();
    assert!(matches!(next, Preparation::Invoke { .. }));
    assert!(middleware.bootstrap.process.0.lock().unwrap().is_empty());
}

struct FailingProcess(Mutex<Vec<Vec<String>>>);
impl ProcessRunner for FailingProcess {
    fn run<'a>(
        &'a self,
        args: &'a [String],
        _: &'a EnvMap,
        _: &'a Path,
        _: bool,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<ProcessOutput, ProcessError>> + Send + 'a>> {
        Box::pin(async move {
            self.0.lock().unwrap().push(args.to_vec());
            Ok(ProcessOutput {
                stdout: vec![],
                exit_code: 1,
            })
        })
    }
}
#[tokio::test]
async fn selected_profile_receives_default_client_and_missing_binding_passes_through() {
    use noko_google_auth::bootstrap::Preparation;
    let middleware = middleware(0);
    {
        let mut files = middleware.bootstrap.storage.0.lock().unwrap();
        files.insert(
            "/config/noko-gmail/oauth-client.json".into(),
            b"client".to_vec(),
        );
    }
    let mut env = EnvMap::new();
    env.insert("XDG_CONFIG_HOME".into(), "/config".into());
    let command = args(&["mail", "list", "--profile", "other"]);
    match middleware
        .bootstrap
        .prepare(&command, &env, CancellationToken::new())
        .await
        .unwrap()
    {
        Preparation::Invoke { env, .. } => assert_eq!(
            env.get("NOKO_GMAIL_CREDENTIAL_OTHER_OAUTH_CLIENT_PATH")
                .map(String::as_str),
            Some("/config/noko-gmail/oauth-client.json")
        ),
        Preparation::Handled(_) => panic!("expected downstream invocation"),
    }
    assert!(middleware.bootstrap.process.0.lock().unwrap().is_empty());
}
#[tokio::test]
async fn failed_provider_login_does_not_publish_binding() {
    use noko_google_auth::bootstrap::Bootstrap;
    let bootstrap = Bootstrap {
        product: GoogleProduct::Service,
        role: "reader".into(),
        profile: ProfileName::parse("dev").unwrap(),
        profile_dir: "/profiles/dev".into(),
        storage: Store(Mutex::new(BTreeMap::new())),
        process: FailingProcess(Mutex::new(vec![])),
    };
    let result = bootstrap
        .prepare(
            &args(&["auth", "login", "--provider", "gcloud"]),
            &EnvMap::new(),
            CancellationToken::new(),
        )
        .await;
    assert!(result.is_err());
    assert!(
        !bootstrap
            .storage
            .0
            .lock()
            .unwrap()
            .contains_key(Path::new("/profiles/dev/provider.json"))
    );
    assert_eq!(bootstrap.process.0.lock().unwrap().len(), 1);
}
#[tokio::test]
async fn failed_revoke_preserves_binding_and_writes_nothing() {
    use noko_google_auth::bootstrap::Bootstrap;
    let mut files = BTreeMap::new();
    files.insert(
        "/profiles/dev/provider.json".into(),
        br#"{"provider":"gcloud","scopes":[]}"#.to_vec(),
    );
    let bootstrap = Bootstrap {
        product: GoogleProduct::Gmail,
        role: "reader".into(),
        profile: ProfileName::parse("dev").unwrap(),
        profile_dir: "/profiles/dev".into(),
        storage: Store(Mutex::new(files)),
        process: FailingProcess(Mutex::new(vec![])),
    };
    let result = bootstrap
        .prepare(
            &args(&[
                "auth",
                "revoke",
                "--profile",
                "dev",
                "--confirm-credential",
                "dev",
            ]),
            &EnvMap::new(),
            CancellationToken::new(),
        )
        .await;
    assert!(result.is_err());
    let files = bootstrap.storage.0.lock().unwrap();
    assert!(files.contains_key(Path::new("/profiles/dev/provider.json")));
    assert_eq!(files.len(), 1);
    assert_eq!(bootstrap.process.0.lock().unwrap().len(), 1);
}
#[tokio::test]
async fn refresh_returns_ready_without_downstream_invocation() {
    use noko_google_auth::bootstrap::Preparation;
    let middleware = middleware(0);
    let result = middleware
        .bootstrap
        .prepare(
            &args(&["auth", "refresh"]),
            &EnvMap::new(),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    match result {
        Preparation::Handled(result) => assert!(
            String::from_utf8(result.stdout)
                .unwrap()
                .contains("\"state\":\"READY\"")
        ),
        Preparation::Invoke { .. } => panic!("expected handled refresh"),
    }
    assert_eq!(middleware.bootstrap.process.0.lock().unwrap().len(), 1);
    assert!(middleware.next.captured.lock().unwrap().is_none());
}

struct TraceStore(Mutex<Vec<PathBuf>>);
impl PrivateStorage for TraceStore {
    fn read(&self, path: &Path) -> Result<Vec<u8>, StorageError> {
        self.0.lock().unwrap().push(path.into());
        Err(StorageError::NotFound)
    }
    fn write(&self, _: &Path, _: &[u8]) -> Result<(), StorageError> {
        Ok(())
    }
    fn delete(&self, _: &Path) -> Result<(), StorageError> {
        Ok(())
    }
}
#[tokio::test]
async fn profile_parse_precedes_callback_and_callback_precedes_provider_policy() {
    use noko_google_auth::bootstrap::Bootstrap;
    let bootstrap = Bootstrap {
        product: GoogleProduct::Gmail,
        role: "reader".into(),
        profile: ProfileName::parse("dev").unwrap(),
        profile_dir: "/profiles/dev".into(),
        storage: TraceStore(Mutex::new(vec![])),
        process: Process(Mutex::new(vec![])),
    };
    let mut env = EnvMap::new();
    env.insert("XDG_CONFIG_HOME".into(), "/config".into());
    assert!(
        bootstrap
            .prepare(
                &args(&[
                    "auth",
                    "login",
                    "--profile",
                    "dev",
                    "--credential",
                    "dev",
                    "--provider",
                    "other"
                ]),
                &env,
                CancellationToken::new()
            )
            .await
            .is_err()
    );
    assert!(bootstrap.storage.0.lock().unwrap().is_empty());
    assert!(
        bootstrap
            .prepare(
                &args(&["auth", "login", "--provider", "other"]),
                &env,
                CancellationToken::new()
            )
            .await
            .is_err()
    );
    let reads = bootstrap.storage.0.lock().unwrap();
    assert!(
        reads
            .iter()
            .any(|path| path.ends_with("oauth-callback.json"))
    );
    assert!(bootstrap.process.0.lock().unwrap().is_empty());
}

#[tokio::test]
async fn callback_is_examined_before_invalid_profile_and_role() {
    use noko_google_auth::bootstrap::Bootstrap;
    let mut env = EnvMap::new();
    env.insert("XDG_CONFIG_HOME".into(), "/config".into());
    for (role, command) in [
        ("reader", args(&["auth", "login", "--profile", "../bad"])),
        ("invalid", args(&["auth", "login"])),
    ] {
        let bootstrap = Bootstrap {
            product: GoogleProduct::Gmail,
            role: role.into(),
            profile: ProfileName::parse("dev").unwrap(),
            profile_dir: "/profiles/dev".into(),
            storage: TraceStore(Mutex::new(vec![])),
            process: Process(Mutex::new(vec![])),
        };
        assert!(
            bootstrap
                .prepare(&command, &env, CancellationToken::new())
                .await
                .is_err()
        );
        assert!(
            bootstrap
                .storage
                .0
                .lock()
                .unwrap()
                .iter()
                .any(|path| path.ends_with("oauth-callback.json"))
        );
        assert!(bootstrap.process.0.lock().unwrap().is_empty());
    }
}

#[tokio::test]
async fn invalid_role_callback_retains_valid_explicit_profile_context() {
    use noko_google_auth::bootstrap::Bootstrap;
    let bootstrap = Bootstrap {
        product: GoogleProduct::Gmail,
        role: "invalid".into(),
        profile: ProfileName::parse("default").unwrap(),
        profile_dir: "/profiles/default".into(),
        storage: TraceStore(Mutex::new(vec![])),
        process: Process(Mutex::new(vec![])),
    };
    let mut env = EnvMap::new();
    env.insert("XDG_CONFIG_HOME".into(), "/config".into());
    env.insert(
        "NOKO_GMAIL_CREDENTIAL_OTHER_OAUTH_CLIENT_JSON".into(),
        "{}".into(),
    );
    assert!(
        bootstrap
            .prepare(
                &args(&["auth", "login", "--profile", "other"]),
                &env,
                CancellationToken::new()
            )
            .await
            .is_err()
    );
    let reads = bootstrap.storage.0.lock().unwrap();
    assert!(
        reads
            .iter()
            .any(|p| p == Path::new("/config/noko-gmail/oauth-callback.json"))
    );
    assert!(
        !reads
            .iter()
            .any(|p| p == Path::new("/config/noko-google-service/oauth-callback.json"))
    );
    assert!(bootstrap.process.0.lock().unwrap().is_empty());
}

#[tokio::test]
async fn middleware_emits_auth_required_envelope_on_preparation_failure() {
    let middleware = middleware(0);
    let result = middleware
        .run(
            CancellationToken::new(),
            &args(&["auth", "login", "--provider", "invalid"]),
            &EnvMap::new(),
            None,
        )
        .await;
    assert_eq!(result.exit_code, 4);
    assert!(result.stdout.is_empty());
    let envelope: serde_json::Value = serde_json::from_slice(&result.stderr).unwrap();
    assert_eq!(
        envelope,
        serde_json::json!({"error":{"code":"AUTH_REQUIRED","message":"Authentication configuration failed"}})
    );
    assert!(middleware.next.captured.lock().unwrap().is_none());
    assert!(middleware.bootstrap.process.0.lock().unwrap().is_empty());
}

struct ForwardNext {
    ready: Mutex<Option<tokio::sync::oneshot::Sender<()>>>,
    received: Mutex<Vec<u8>>,
    saw_cancel: std::sync::atomic::AtomicBool,
}
impl Runner for ForwardNext {
    fn run<'a>(
        &'a self,
        cancel: CancellationToken,
        _: &'a [String],
        _: &'a EnvMap,
        stdin: Option<&'a mut (dyn AsyncRead + Unpin + Send)>,
    ) -> Pin<Box<dyn Future<Output = RunResult> + Send + 'a>> {
        Box::pin(async move {
            use tokio::io::AsyncReadExt;
            let mut bytes = Vec::new();
            stdin.unwrap().read_to_end(&mut bytes).await.unwrap();
            *self.received.lock().unwrap() = bytes;
            self.ready.lock().unwrap().take().unwrap().send(()).unwrap();
            cancel.cancelled().await;
            self.saw_cancel
                .store(true, std::sync::atomic::Ordering::SeqCst);
            RunResult {
                stdout: vec![],
                stderr: vec![],
                exit_code: 7,
            }
        })
    }
}
#[tokio::test]
async fn middleware_forwards_stdin_and_live_cancellation_to_downstream() {
    use tokio::io::AsyncWriteExt;
    let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
    let middleware = BootstrapMiddleware {
        bootstrap: Bootstrap {
            product: GoogleProduct::Gmail,
            role: "reader".into(),
            profile: ProfileName::parse("dev").unwrap(),
            profile_dir: "/profiles/dev".into(),
            storage: Store(Mutex::new(BTreeMap::new())),
            process: Process(Mutex::new(vec![])),
        },
        next: ForwardNext {
            ready: Mutex::new(Some(ready_tx)),
            received: Mutex::new(vec![]),
            saw_cancel: std::sync::atomic::AtomicBool::new(false),
        },
    };
    let (mut writer, mut reader) = tokio::io::duplex(64);
    writer.write_all(b"streamed input").await.unwrap();
    writer.shutdown().await.unwrap();
    let token = CancellationToken::new();
    let trigger = token.clone();
    let canceller = async move {
        ready_rx.await.unwrap();
        trigger.cancel();
    };
    let command = args(&["mail", "list"]);
    let env = EnvMap::new();
    let work = middleware.run(token, &command, &env, Some(&mut reader));
    let (result, ()) = tokio::time::timeout(std::time::Duration::from_secs(2), async {
        tokio::join!(work, canceller)
    })
    .await
    .unwrap();
    assert_eq!(result.exit_code, 7);
    assert_eq!(*middleware.next.received.lock().unwrap(), b"streamed input");
    assert!(
        middleware
            .next
            .saw_cancel
            .load(std::sync::atomic::Ordering::SeqCst)
    );
    assert!(middleware.bootstrap.process.0.lock().unwrap().is_empty());
}

#[tokio::test]
async fn gmail_gcloud_requires_valid_desktop_client_before_spawn() {
    let minimal = br#"{"installed":{"client_id":"abc"}}"#;
    for invalid in [
        None,
        Some(r#"{"installed":{"client_id":"abc","token_uri":"https://invalid.example/token"}}"#),
        Some(r#"{"installed":{"client_id":"abc","auth_uri":"https://invalid.example/auth"}}"#),
        Some(r#"{"web":{"client_id":"abc"}}"#),
    ] {
        let middleware = middleware(0);
        let mut env = EnvMap::new();
        if let Some(invalid) = invalid {
            env.insert("NOKO_GMAIL_OAUTH_CLIENT_JSON".into(), invalid.into());
        }
        let result = middleware
            .run(
                CancellationToken::new(),
                &args(&["auth", "login", "--provider", "gcloud"]),
                &env,
                None,
            )
            .await;
        assert_eq!(result.exit_code, 4);
        assert!(middleware.bootstrap.process.0.lock().unwrap().is_empty());
        assert!(
            !middleware
                .bootstrap
                .storage
                .0
                .lock()
                .unwrap()
                .contains_key(Path::new("/profiles/dev/oauth-client.json"))
        );
    }
    for via_file in [false, true] {
        let middleware = middleware(0);
        let mut env = EnvMap::new();
        if via_file {
            middleware
                .bootstrap
                .storage
                .0
                .lock()
                .unwrap()
                .insert("/input/client.json".into(), minimal.to_vec());
            env.insert(
                "NOKO_GMAIL_OAUTH_CLIENT_PATH".into(),
                "/input/client.json".into(),
            );
        } else {
            env.insert(
                "NOKO_GMAIL_OAUTH_CLIENT_JSON".into(),
                std::str::from_utf8(minimal).unwrap().into(),
            );
        }
        let result = middleware
            .run(
                CancellationToken::new(),
                &args(&["auth", "login", "--provider", "gcloud"]),
                &env,
                None,
            )
            .await;
        assert_eq!(result.exit_code, 0);
        let calls = middleware.bootstrap.process.0.lock().unwrap();
        assert_eq!(calls.len(), 2);
        assert!(
            calls[0]
                .0
                .iter()
                .any(|arg| arg == "--client-id-file=/profiles/dev/oauth-client.json")
        );
        assert_eq!(
            middleware
                .bootstrap
                .storage
                .0
                .lock()
                .unwrap()
                .get(Path::new("/profiles/dev/oauth-client.json"))
                .unwrap(),
            minimal
        );
    }
}
