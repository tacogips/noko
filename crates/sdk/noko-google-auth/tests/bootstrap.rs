use noko_google_auth::{bootstrap::validate_revoke_selection, product::GoogleProduct};
fn args(values: &[&str]) -> Vec<String> {
    values.iter().map(|s| (*s).to_owned()).collect()
}
#[test]
fn guarded_revoke_requires_explicit_unique_confirmed_profile() {
    for flags in [
        vec![],
        vec!["--profile", "dev"],
        vec!["--profile", "dev", "--confirm-credential", "wrong"],
        vec![
            "--profile",
            "dev",
            "--credential",
            "dev",
            "--confirm-credential",
            "dev",
        ],
        vec!["--profile", "--confirm-credential", "dev"],
    ] {
        assert!(validate_revoke_selection(GoogleProduct::Gmail, &args(&flags)).is_err());
    }
    assert_eq!(
        validate_revoke_selection(
            GoogleProduct::Gmail,
            &args(&["--profile", "dev", "--confirm-credential", "dev"])
        )
        .unwrap()
        .as_str(),
        "dev"
    );
}

struct Store(std::sync::Mutex<Vec<String>>);
impl noko_google_auth::storage::PrivateStorage for Store {
    fn read(
        &self,
        path: &std::path::Path,
    ) -> Result<Vec<u8>, noko_google_auth::storage::StorageError> {
        if path.to_string_lossy() == "/input" {
            return Ok(br#"{"installed":{"client_id":"abc","auth_uri":"https://accounts.google.com/o/oauth2/auth","token_uri":"https://oauth2.googleapis.com/token","redirect_uris":["http://127.0.0.1:8080/callback"]}}"#.to_vec());
        }
        Err(noko_google_auth::storage::StorageError::NotFound)
    }
    fn write(
        &self,
        p: &std::path::Path,
        _: &[u8],
    ) -> Result<(), noko_google_auth::storage::StorageError> {
        self.0.lock().unwrap().push(format!(
            "write:{}",
            p.file_name().unwrap().to_string_lossy()
        ));
        Ok(())
    }
    fn delete(&self, p: &std::path::Path) -> Result<(), noko_google_auth::storage::StorageError> {
        self.0.lock().unwrap().push(format!(
            "delete:{}",
            p.file_name().unwrap().to_string_lossy()
        ));
        Ok(())
    }
}
struct Process {
    calls: std::sync::atomic::AtomicUsize,
    exit: i32,
}
impl noko_google_auth::gcloud::ProcessRunner for Process {
    fn run<'a>(
        &'a self,
        _: &'a [String],
        _: &'a noko_tool_kit::EnvMap,
        _: &'a std::path::Path,
        _: bool,
        _: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<
                        noko_google_auth::gcloud::ProcessOutput,
                        noko_google_auth::gcloud::ProcessError,
                    >,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Ok(noko_google_auth::gcloud::ProcessOutput {
                stdout: vec![],
                exit_code: self.exit,
            })
        })
    }
}
#[tokio::test]
async fn revoke_requires_confirmation_and_commits_only_after_success() {
    use noko_google_auth::bootstrap::revoke_bound_profile;
    use std::sync::atomic::{AtomicUsize, Ordering};
    let store = Store(std::sync::Mutex::new(vec![]));
    let mut proc = Process {
        calls: AtomicUsize::new(0),
        exit: 1,
    };
    let env = noko_tool_kit::EnvMap::new();
    let dir = std::path::Path::new("/profile");
    let cancel = tokio_util::sync::CancellationToken::new();
    assert!(
        revoke_bound_profile(
            GoogleProduct::Gmail,
            &args(&["--profile", "dev"]),
            dir,
            &env,
            &store,
            &proc,
            cancel.clone()
        )
        .await
        .is_err()
    );
    assert_eq!(proc.calls.load(Ordering::SeqCst), 0);
    let flags = args(&["--profile", "dev", "--confirm-credential", "dev"]);
    assert!(
        revoke_bound_profile(
            GoogleProduct::Gmail,
            &flags,
            dir,
            &env,
            &store,
            &proc,
            cancel.clone()
        )
        .await
        .is_err()
    );
    assert!(store.0.lock().unwrap().is_empty());
    proc.exit = 0;
    revoke_bound_profile(
        GoogleProduct::Gmail,
        &flags,
        dir,
        &env,
        &store,
        &proc,
        cancel,
    )
    .await
    .unwrap();
    assert_eq!(
        *store.0.lock().unwrap(),
        ["write:.migration-complete", "delete:provider.json"]
    );
}

struct Next(i32);
impl noko_tool_kit::Runner for Next {
    fn run<'a>(
        &'a self,
        _: tokio_util::sync::CancellationToken,
        _: &'a [String],
        _: &'a noko_tool_kit::EnvMap,
        _: Option<&'a mut (dyn tokio::io::AsyncRead + Unpin + Send)>,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = noko_tool_kit::RunResult> + Send + 'a>>
    {
        Box::pin(async move {
            noko_tool_kit::RunResult {
                stdout: vec![],
                stderr: vec![],
                exit_code: self.0,
            }
        })
    }
}
#[tokio::test]
async fn logout_cleanup_only_follows_successful_downstream() {
    use noko_google_auth::{
        bootstrap::{Bootstrap, BootstrapMiddleware},
        env::ProfileName,
    };
    use noko_tool_kit::Runner;
    use std::sync::atomic::AtomicUsize;
    for (exit, expected_changes) in [(0, 3), (1, 0)] {
        let middleware = BootstrapMiddleware {
            bootstrap: Bootstrap {
                product: GoogleProduct::Gmail,
                role: "reader".into(),
                profile: ProfileName::parse("dev").unwrap(),
                profile_dir: "/profile".into(),
                storage: Store(std::sync::Mutex::new(vec![])),
                process: Process {
                    calls: AtomicUsize::new(0),
                    exit: 0,
                },
            },
            next: Next(exit),
        };
        let result = middleware
            .run(
                tokio_util::sync::CancellationToken::new(),
                &args(&["auth", "logout"]),
                &noko_tool_kit::EnvMap::new(),
                None,
            )
            .await;
        assert_eq!(result.exit_code, exit);
        assert_eq!(
            middleware.bootstrap.storage.0.lock().unwrap().len(),
            expected_changes
        );
    }
}

struct LoginProcess(std::sync::atomic::AtomicUsize);
impl noko_google_auth::gcloud::ProcessRunner for LoginProcess {
    fn run<'a>(
        &'a self,
        _: &'a [String],
        _: &'a noko_tool_kit::EnvMap,
        _: &'a std::path::Path,
        _: bool,
        _: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<
                        noko_google_auth::gcloud::ProcessOutput,
                        noko_google_auth::gcloud::ProcessError,
                    >,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Ok(noko_google_auth::gcloud::ProcessOutput {
                stdout: b"token".to_vec(),
                exit_code: 0,
            })
        })
    }
}
#[tokio::test]
async fn login_checks_callback_before_process_and_publishes_binding_after_token() {
    use noko_google_auth::{
        bootstrap::{Bootstrap, Preparation},
        env::ProfileName,
    };
    use std::sync::atomic::{AtomicUsize, Ordering};
    let bootstrap = Bootstrap {
        product: GoogleProduct::Service,
        role: "reader".into(),
        profile: ProfileName::parse("dev").unwrap(),
        profile_dir: "/profile".into(),
        storage: Store(std::sync::Mutex::new(vec![])),
        process: LoginProcess(AtomicUsize::new(0)),
    };
    let command = args(&["auth", "login", "--provider", "gcloud"]);
    let mut env = noko_tool_kit::EnvMap::new();
    env.insert(
        "NOKO_GOOGLE_SERVICE_OAUTH_REDIRECT_URI".into(),
        "http://evil.example/".into(),
    );
    assert!(
        bootstrap
            .prepare(&command, &env, tokio_util::sync::CancellationToken::new())
            .await
            .is_err()
    );
    assert_eq!(bootstrap.process.0.load(Ordering::SeqCst), 0);
    env.clear();
    assert!(matches!(
        bootstrap
            .prepare(&command, &env, tokio_util::sync::CancellationToken::new())
            .await,
        Ok(Preparation::Handled(_))
    ));
    assert_eq!(bootstrap.process.0.load(Ordering::SeqCst), 2);
    let operations = bootstrap.storage.0.lock().unwrap();
    assert_eq!(operations.len(), 3);
    assert!(operations[0].starts_with("write:.noko-init-"));
    assert_eq!(
        operations[1],
        operations[0].replacen("write:", "delete:", 1)
    );
    assert_eq!(operations[2], "write:provider.json");
}

#[tokio::test]
async fn service_registration_validates_and_writes_client_and_callback() {
    use noko_google_auth::{
        bootstrap::{Bootstrap, Preparation},
        env::ProfileName,
    };
    use std::sync::atomic::AtomicUsize;
    let bootstrap = Bootstrap {
        product: GoogleProduct::Service,
        role: "reader".into(),
        profile: ProfileName::parse("dev").unwrap(),
        profile_dir: "/profile".into(),
        storage: Store(std::sync::Mutex::new(vec![])),
        process: LoginProcess(AtomicUsize::new(0)),
    };
    let mut env = noko_tool_kit::EnvMap::new();
    env.insert("XDG_CONFIG_HOME".into(), "/config".into());
    let result = bootstrap
        .prepare(
            &args(&["clients", "register", "--file", "/input"]),
            &env,
            tokio_util::sync::CancellationToken::new(),
        )
        .await;
    assert!(matches!(result, Ok(Preparation::Handled(_))));
    assert_eq!(
        *bootstrap.storage.0.lock().unwrap(),
        ["write:oauth-client.json", "write:oauth-callback.json"]
    );
}

struct FixtureStore(std::collections::BTreeMap<std::path::PathBuf, Vec<u8>>);
impl noko_google_auth::storage::PrivateStorage for FixtureStore {
    fn read(
        &self,
        path: &std::path::Path,
    ) -> Result<Vec<u8>, noko_google_auth::storage::StorageError> {
        self.0
            .get(path)
            .cloned()
            .ok_or(noko_google_auth::storage::StorageError::NotFound)
    }
    fn write(
        &self,
        _: &std::path::Path,
        _: &[u8],
    ) -> Result<(), noko_google_auth::storage::StorageError> {
        Ok(())
    }
    fn delete(&self, _: &std::path::Path) -> Result<(), noko_google_auth::storage::StorageError> {
        Ok(())
    }
}
#[tokio::test]
async fn product_client_prevents_service_callback_fallback() {
    use noko_google_auth::{
        bootstrap::{Bootstrap, Preparation},
        env::ProfileName,
    };
    use std::sync::atomic::AtomicUsize;
    let mut files = std::collections::BTreeMap::new();
    files.insert(
        "/config/noko-gmail/oauth-client.json".into(),
        b"client".to_vec(),
    );
    files.insert(
        "/config/noko-google-service/oauth-callback.json".into(),
        br#"{"OAUTH_REDIRECT_URI":"http://evil.example/"}"#.to_vec(),
    );
    let bootstrap = Bootstrap {
        product: GoogleProduct::Gmail,
        role: "reader".into(),
        profile: ProfileName::parse("dev").unwrap(),
        profile_dir: "/profile".into(),
        storage: FixtureStore(files),
        process: LoginProcess(AtomicUsize::new(0)),
    };
    let mut env = noko_tool_kit::EnvMap::new();
    env.insert("XDG_CONFIG_HOME".into(), "/config".into());
    match bootstrap
        .prepare(
            &args(&["auth", "login"]),
            &env,
            tokio_util::sync::CancellationToken::new(),
        )
        .await
        .unwrap()
    {
        Preparation::Invoke { env, .. } => assert_eq!(
            env.get("NOKO_GMAIL_OAUTH_CLIENT_PATH").map(String::as_str),
            Some("/config/noko-gmail/oauth-client.json")
        ),
        Preparation::Handled(_) => panic!("expected downstream invocation"),
    }
}

#[test]
fn resolves_profile_and_state_without_process_environment() {
    use noko_google_auth::bootstrap::Bootstrap;
    use std::sync::atomic::AtomicUsize;
    let mut env = noko_tool_kit::EnvMap::new();
    env.insert("XDG_STATE_HOME".into(), "/state".into());
    let storage = || Store(std::sync::Mutex::new(vec![]));
    let process = || LoginProcess(AtomicUsize::new(0));
    let bootstrap = Bootstrap::resolve(
        GoogleProduct::Gmail,
        "reader",
        None,
        None,
        &env,
        storage(),
        process(),
    )
    .unwrap();
    assert_eq!(bootstrap.profile.as_str(), "gmail-personal");
    assert_eq!(
        bootstrap.profile_dir,
        std::path::Path::new("/state/noko-gmail/providers/reader/gmail-personal")
    );
    assert!(
        Bootstrap::resolve(
            GoogleProduct::Gmail,
            "../bad",
            None,
            None,
            &env,
            storage(),
            process()
        )
        .is_err()
    );
}

#[tokio::test]
async fn explicit_profile_selects_its_own_binding() {
    use noko_google_auth::{
        bootstrap::{Bootstrap, Preparation},
        env::ProfileName,
    };
    use std::sync::atomic::{AtomicUsize, Ordering};
    let mut files = std::collections::BTreeMap::new();
    files.insert(
        "/profiles/other/provider.json".into(),
        br#"{"provider":"gcloud","scopes":[]}"#.to_vec(),
    );
    let bootstrap = Bootstrap {
        product: GoogleProduct::Gmail,
        role: "reader".into(),
        profile: ProfileName::parse("default").unwrap(),
        profile_dir: "/profiles/default".into(),
        storage: FixtureStore(files),
        process: LoginProcess(AtomicUsize::new(0)),
    };
    let result = bootstrap
        .prepare(
            &args(&["auth", "status", "--profile", "other"]),
            &noko_tool_kit::EnvMap::new(),
            tokio_util::sync::CancellationToken::new(),
        )
        .await
        .unwrap();
    match result {
        Preparation::Handled(result) => assert!(
            String::from_utf8(result.stdout)
                .unwrap()
                .contains("\"profile\":\"other\"")
        ),
        Preparation::Invoke { .. } => panic!("expected handled status"),
    }
    assert_eq!(bootstrap.process.0.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn login_refuses_hostname_and_zero_callback_port() {
    use noko_google_auth::{bootstrap::Bootstrap, env::ProfileName};
    use std::sync::atomic::{AtomicUsize, Ordering};
    let bootstrap = Bootstrap {
        product: GoogleProduct::Service,
        role: "reader".into(),
        profile: ProfileName::parse("dev").unwrap(),
        profile_dir: "/profile".into(),
        storage: Store(std::sync::Mutex::new(vec![])),
        process: LoginProcess(AtomicUsize::new(0)),
    };
    for (key, value) in [
        ("NOKO_GOOGLE_SERVICE_OAUTH_LISTEN_HOST", "localhost"),
        ("NOKO_GOOGLE_SERVICE_OAUTH_LISTEN_PORT", "0"),
    ] {
        let mut env = noko_tool_kit::EnvMap::new();
        env.insert(key.into(), value.into());
        assert!(
            bootstrap
                .prepare(
                    &args(&["auth", "login", "--provider", "gcloud"]),
                    &env,
                    tokio_util::sync::CancellationToken::new()
                )
                .await
                .is_err()
        );
    }
    assert_eq!(bootstrap.process.0.load(Ordering::SeqCst), 0);
}
#[tokio::test]
async fn legacy_product_client_precedes_shared_client() {
    use noko_google_auth::{
        bootstrap::{Bootstrap, Preparation},
        env::{ProfileName, legacy_xdg_directory},
    };
    use std::sync::atomic::AtomicUsize;
    let mut env = noko_tool_kit::EnvMap::new();
    env.insert("XDG_CONFIG_HOME".into(), "/config".into());
    let legacy = legacy_xdg_directory(&env, GoogleProduct::Gmail, false)
        .unwrap()
        .join("oauth-client.json");
    let mut files = std::collections::BTreeMap::new();
    files.insert(legacy.clone(), b"client".to_vec());
    files.insert(
        "/config/noko-google-service/oauth-client.json".into(),
        b"service".to_vec(),
    );
    let bootstrap = Bootstrap {
        product: GoogleProduct::Gmail,
        role: "reader".into(),
        profile: ProfileName::parse("dev").unwrap(),
        profile_dir: "/profile".into(),
        storage: FixtureStore(files),
        process: LoginProcess(AtomicUsize::new(0)),
    };
    match bootstrap
        .prepare(
            &args(&["auth", "login"]),
            &env,
            tokio_util::sync::CancellationToken::new(),
        )
        .await
        .unwrap()
    {
        Preparation::Invoke { env, .. } => assert_eq!(
            env.get("NOKO_GMAIL_OAUTH_CLIENT_PATH").map(String::as_str),
            legacy.to_str()
        ),
        Preparation::Handled(_) => panic!("expected downstream invocation"),
    }
}

#[tokio::test]
async fn explicit_source_shadows_binding_and_invalid_binding_never_spawns() {
    use noko_google_auth::{
        bootstrap::{Bootstrap, Preparation},
        env::ProfileName,
    };
    use std::sync::atomic::{AtomicUsize, Ordering};
    let mut files = std::collections::BTreeMap::new();
    files.insert("/profile/provider.json".into(), b"not json".to_vec());
    let bootstrap = Bootstrap {
        product: GoogleProduct::Gmail,
        role: "reader".into(),
        profile: ProfileName::parse("dev").unwrap(),
        profile_dir: "/profile".into(),
        storage: FixtureStore(files),
        process: LoginProcess(AtomicUsize::new(0)),
    };
    let command = args(&["auth", "status"]);
    let mut env = noko_tool_kit::EnvMap::new();
    assert!(
        bootstrap
            .prepare(&command, &env, tokio_util::sync::CancellationToken::new())
            .await
            .is_err()
    );
    assert_eq!(bootstrap.process.0.load(Ordering::SeqCst), 0);
    env.insert("NOKO_GMAIL_ACCESS_TOKEN".into(), String::new());
    assert!(matches!(
        bootstrap
            .prepare(&command, &env, tokio_util::sync::CancellationToken::new())
            .await,
        Ok(Preparation::Invoke { .. })
    ));
    assert_eq!(bootstrap.process.0.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn help_precedes_profile_parsing_and_invalid_provider_never_spawns() {
    use noko_google_auth::{
        bootstrap::{Bootstrap, Preparation},
        env::ProfileName,
    };
    use std::sync::atomic::{AtomicUsize, Ordering};
    let bootstrap = Bootstrap {
        product: GoogleProduct::Gmail,
        role: "reader".into(),
        profile: ProfileName::parse("dev").unwrap(),
        profile_dir: "/profile".into(),
        storage: Store(std::sync::Mutex::new(vec![])),
        process: LoginProcess(AtomicUsize::new(0)),
    };
    let env = noko_tool_kit::EnvMap::new();
    for command in [
        args(&[
            "auth",
            "login",
            "--provider",
            "gcloud",
            "--profile",
            "--help",
        ]),
        args(&["auth", "--help", "--profile"]),
    ] {
        assert!(matches!(
            bootstrap
                .prepare(&command, &env, tokio_util::sync::CancellationToken::new())
                .await,
            Ok(Preparation::Handled(_) | Preparation::Invoke { .. })
        ));
    }
    assert!(
        bootstrap
            .prepare(
                &args(&["auth", "status", "--provider", "gcloud"]),
                &env,
                tokio_util::sync::CancellationToken::new()
            )
            .await
            .is_err()
    );
    assert!(
        bootstrap
            .prepare(
                &args(&["auth", "login", "--provider", "other"]),
                &env,
                tokio_util::sync::CancellationToken::new()
            )
            .await
            .is_err()
    );
    assert_eq!(bootstrap.process.0.load(Ordering::SeqCst), 0);
}
struct CaptureProcess(std::sync::Mutex<Vec<(Vec<String>, bool)>>);
impl noko_google_auth::gcloud::ProcessRunner for CaptureProcess {
    fn run<'a>(
        &'a self,
        args: &'a [String],
        _: &'a noko_tool_kit::EnvMap,
        _: &'a std::path::Path,
        interactive: bool,
        _: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<
                        noko_google_auth::gcloud::ProcessOutput,
                        noko_google_auth::gcloud::ProcessError,
                    >,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            self.0.lock().unwrap().push((args.to_vec(), interactive));
            Ok(noko_google_auth::gcloud::ProcessOutput {
                stdout: b"token".to_vec(),
                exit_code: 0,
            })
        })
    }
}
#[tokio::test]
async fn login_forwards_account_scope_and_no_open() {
    use noko_google_auth::{bootstrap::Bootstrap, env::ProfileName};
    let bootstrap = Bootstrap {
        product: GoogleProduct::Service,
        role: "reader".into(),
        profile: ProfileName::parse("dev").unwrap(),
        profile_dir: "/profile".into(),
        storage: Store(std::sync::Mutex::new(vec![])),
        process: CaptureProcess(std::sync::Mutex::new(vec![])),
    };
    let result = bootstrap
        .prepare(
            &args(&[
                "auth",
                "login",
                "--provider",
                "gcloud",
                "--account",
                "test@example.invalid",
                "--scope",
                "openid",
                "--timeout",
                "42",
                "--no-open",
            ]),
            &noko_tool_kit::EnvMap::new(),
            tokio_util::sync::CancellationToken::new(),
        )
        .await;
    assert!(result.is_ok());
    let calls = bootstrap.process.0.lock().unwrap();
    assert_eq!(calls.len(), 2);
    assert!(calls[0].1);
    assert!(calls[0].0.iter().any(|arg| arg == "test@example.invalid"));
    assert!(
        calls[0]
            .0
            .iter()
            .any(|arg| arg == "--scopes=openid,https://www.googleapis.com/auth/cloud-platform")
    );
    assert!(calls[0].0.iter().any(|arg| arg == "--no-launch-browser"));
    assert!(!calls[1].1);
}

struct CaptureDirectory(std::sync::Mutex<Vec<std::path::PathBuf>>);
impl noko_google_auth::gcloud::ProcessRunner for CaptureDirectory {
    fn run<'a>(
        &'a self,
        _: &'a [String],
        _: &'a noko_tool_kit::EnvMap,
        dir: &'a std::path::Path,
        _: bool,
        _: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<
                        noko_google_auth::gcloud::ProcessOutput,
                        noko_google_auth::gcloud::ProcessError,
                    >,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            self.0.lock().unwrap().push(dir.to_owned());
            Ok(noko_google_auth::gcloud::ProcessOutput {
                stdout: b"token".to_vec(),
                exit_code: 0,
            })
        })
    }
}
#[tokio::test]
async fn legacy_binding_uses_legacy_profile_and_respects_revocation() {
    use noko_google_auth::{
        bootstrap::{Bootstrap, Preparation},
        env::{ProfileName, legacy_xdg_directory},
    };
    let mut env = noko_tool_kit::EnvMap::new();
    env.insert("XDG_STATE_HOME".into(), "/state".into());
    let legacy = legacy_xdg_directory(&env, GoogleProduct::Gmail, true)
        .unwrap()
        .join("providers/reader/dev");
    for revoked in [false, true] {
        let mut files = std::collections::BTreeMap::new();
        files.insert(
            legacy.join("provider.json"),
            br#"{"provider":"gcloud","scopes":[]}"#.to_vec(),
        );
        if revoked {
            files.insert(
                "/state/noko-gmail/providers/reader/dev/.migration-complete".into(),
                b"revoked".to_vec(),
            );
        }
        let bootstrap = Bootstrap {
            product: GoogleProduct::Gmail,
            role: "reader".into(),
            profile: ProfileName::parse("dev").unwrap(),
            profile_dir: "/state/noko-gmail/providers/reader/dev".into(),
            storage: FixtureStore(files),
            process: CaptureDirectory(std::sync::Mutex::new(vec![])),
        };
        let result = bootstrap
            .prepare(
                &args(&["auth", "status"]),
                &env,
                tokio_util::sync::CancellationToken::new(),
            )
            .await
            .unwrap();
        if revoked {
            assert!(matches!(result, Preparation::Invoke { .. }));
            assert!(bootstrap.process.0.lock().unwrap().is_empty());
        } else {
            assert!(matches!(result, Preparation::Handled(_)));
            assert_eq!(
                bootstrap.process.0.lock().unwrap().as_slice(),
                std::slice::from_ref(&legacy)
            );
        }
    }
}

#[tokio::test]
async fn marketing_subproduct_selects_default_and_explicit_profile_wins() {
    use noko_google_auth::{
        bootstrap::{Bootstrap, Preparation},
        env::ProfileName,
    };
    use std::sync::atomic::{AtomicUsize, Ordering};
    let mut files = std::collections::BTreeMap::new();
    for profile in ["adsense-reader", "custom"] {
        files.insert(
            std::path::Path::new("/profiles")
                .join(profile)
                .join("provider.json"),
            br#"{"provider":"gcloud","scopes":[]}"#.to_vec(),
        );
    }
    let bootstrap = Bootstrap {
        product: GoogleProduct::Marketing,
        role: "reader".into(),
        profile: ProfileName::parse("google-ads-reader").unwrap(),
        profile_dir: "/profiles/google-ads-reader".into(),
        storage: FixtureStore(files),
        process: LoginProcess(AtomicUsize::new(0)),
    };
    for (command, profile) in [
        (
            args(&["auth", "status", "--product", "adsense"]),
            "adsense-reader",
        ),
        (
            args(&["auth", "status", "--product=adsense", "--profile", "custom"]),
            "custom",
        ),
    ] {
        match bootstrap
            .prepare(
                &command,
                &noko_tool_kit::EnvMap::new(),
                tokio_util::sync::CancellationToken::new(),
            )
            .await
            .unwrap()
        {
            Preparation::Handled(result) => assert!(
                String::from_utf8(result.stdout)
                    .unwrap()
                    .contains(&format!("\"profile\":\"{profile}\""))
            ),
            Preparation::Invoke { .. } => panic!("expected status metadata"),
        }
    }
    assert_eq!(bootstrap.process.0.load(Ordering::SeqCst), 2);
}
#[tokio::test]
async fn marketing_role_restrictions_and_service_account_pass_through() {
    use noko_google_auth::{
        bootstrap::{Bootstrap, Preparation},
        env::ProfileName,
    };
    use std::sync::atomic::{AtomicUsize, Ordering};
    let bootstrap = Bootstrap {
        product: GoogleProduct::Marketing,
        role: "writer".into(),
        profile: ProfileName::parse("google-ads-writer").unwrap(),
        profile_dir: "/profiles/google-ads-writer".into(),
        storage: FixtureStore(Default::default()),
        process: LoginProcess(AtomicUsize::new(0)),
    };
    assert!(
        bootstrap
            .prepare(
                &args(&["auth", "status", "--product", "adsense"]),
                &noko_tool_kit::EnvMap::new(),
                tokio_util::sync::CancellationToken::new()
            )
            .await
            .is_err()
    );
    let mut files = std::collections::BTreeMap::new();
    files.insert("/profile/provider.json".into(), b"invalid".to_vec());
    let bootstrap = Bootstrap {
        product: GoogleProduct::Gmail,
        role: "reader".into(),
        profile: ProfileName::parse("dev").unwrap(),
        profile_dir: "/profile".into(),
        storage: FixtureStore(files),
        process: LoginProcess(AtomicUsize::new(0)),
    };
    let mut env = noko_tool_kit::EnvMap::new();
    env.insert("NOKO_GMAIL_SERVICE_ACCOUNT_JSON".into(), "{}".into());
    assert!(matches!(
        bootstrap
            .prepare(
                &args(&["auth", "status"]),
                &env,
                tokio_util::sync::CancellationToken::new()
            )
            .await,
        Ok(Preparation::Invoke { .. })
    ));
    assert_eq!(bootstrap.process.0.load(Ordering::SeqCst), 0);
    assert!(
        bootstrap
            .prepare(
                &args(&["auth", "status", "--product", "admob"]),
                &env,
                tokio_util::sync::CancellationToken::new()
            )
            .await
            .is_err()
    );
}
