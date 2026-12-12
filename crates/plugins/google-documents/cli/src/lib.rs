#![forbid(unsafe_code)]
//! Tier-neutral command parsing and local authorization.
use noko_plugin_gdocs_core::{DocProduct, DocRole, catalog};
use noko_tool_kit::EnvMap;
pub use serde_json;
use std::{collections::BTreeMap, future::Future, pin::Pin};
mod auth;
mod auth_flow;

#[derive(Debug, PartialEq, Eq)]
pub struct Response {
    pub output: String,
    pub exit_code: i32,
}

/// Implements provider operations for a single tier.
pub trait CommandHandler {
    fn validate(
        &self,
        _command: &str,
        _flags: &BTreeMap<String, Option<String>>,
    ) -> Result<(), String> {
        Err("COMMAND_UNAVAILABLE".into())
    }
    fn handle<'a>(
        &'a self,
        command: &'a str,
        flags: &'a BTreeMap<String, Option<String>>,
        credential: &'a str,
        env: &'a EnvMap,
    ) -> Pin<Box<dyn Future<Output = Result<String, String>> + 'a>>;
}
/// Fail closed when no tier implementation has been provided.
pub struct UnavailableHandler;
impl CommandHandler for UnavailableHandler {
    fn handle<'a>(
        &'a self,
        _: &'a str,
        _: &'a BTreeMap<String, Option<String>>,
        _: &'a str,
        _: &'a EnvMap,
    ) -> Pin<Box<dyn Future<Output = Result<String, String>> + 'a>> {
        Box::pin(async { Err("COMMAND_UNAVAILABLE".into()) })
    }
}
fn fail(code: &str, exit_code: i32) -> Response {
    Response {
        output: code.to_owned(),
        exit_code,
    }
}

fn scrub_output(output: &str, credential: &str) -> Result<String, noko_redact::RedactionFailure> {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    redactor.register_exact_secret(credential);
    if serde_json::from_str::<serde_json::Value>(output).is_ok() {
        redactor.scrub_json_response(output)
    } else {
        redactor.scrub_response(output)
    }
}

fn redaction_failure(credential: &str) -> Response {
    for message in [
        "REDACTION_FAILURE",
        "Unable to safely render output",
        "!",
        "?",
    ] {
        if scrub_output(message, credential).is_ok_and(|checked| checked == message) {
            return fail(message, 2);
        }
    }
    fail("?", 2)
}

/// Verifies the scopes associated with a directly supplied access token.
pub trait GrantInspector {
    fn inspect<'a>(
        &'a self,
        token: &'a str,
        scope: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<bool, ()>> + 'a>>;
}

struct GoogleGrantInspector;
impl GrantInspector for GoogleGrantInspector {
    fn inspect<'a>(
        &'a self,
        token: &'a str,
        scope: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<bool, ()>> + 'a>> {
        Box::pin(inspect_grant_at(
            "https://oauth2.googleapis.com/tokeninfo",
            token,
            scope,
        ))
    }
}

/// Inspect a supplied grant at an explicitly provided endpoint.
#[allow(clippy::result_unit_err)] // Matches the GrantInspector contract.
pub async fn inspect_grant_at(endpoint: &str, token: &str, scope: &str) -> Result<bool, ()> {
    use noko_httpx::HttpDoer;
    let mut url = noko_httpx::validate_endpoint(endpoint).map_err(|_| ())?;
    url.query_pairs_mut().append_pair("access_token", token);
    let request = http::Request::get(url.as_str())
        .body(bytes::Bytes::new())
        .map_err(|_| ())?;
    let client = noko_plugin_gdocs_core::transport(Default::default());
    let cancel = tokio_util::sync::CancellationToken::new();
    let response = client.execute(request, &cancel).await.map_err(|_| ())?;
    if !response.status().is_success() {
        return Err(());
    }
    let body = noko_httpx::read_body(response, 64 * 1024)
        .await
        .map_err(|_| ())?;
    let value: serde_json::Value = serde_json::from_slice(&body).map_err(|_| ())?;
    let scopes = value
        .get("scope")
        .and_then(serde_json::Value::as_str)
        .ok_or(())?;
    Ok(scopes.split_whitespace().any(|granted| granted == scope))
}

/// Process a command with an explicitly supplied environment and tier implementation.
pub async fn run_with_env(
    product: DocProduct,
    role: DocRole,
    args: &[String],
    env: &EnvMap,
    handler: &dyn CommandHandler,
) -> Response {
    let opener = noko_oauth::PlatformBrowserOpener {
        spawner: noko_oauth::TokioProcessSpawner,
        clock: Box::new(noko_clock::SystemClock),
    };
    run_with_browser(product, role, args, env, handler, &opener).await
}

/// Run with an injected browser opener, allowing headless operation and testing.
pub async fn run_with_browser(
    product: DocProduct,
    role: DocRole,
    args: &[String],
    env: &EnvMap,
    handler: &dyn CommandHandler,
    opener: &dyn noko_oauth::BrowserOpener,
) -> Response {
    run_with_inspector(
        product,
        role,
        args,
        env,
        handler,
        opener,
        &GoogleGrantInspector,
    )
    .await
}

/// Run with injected grant inspection for offline embedding and tests.
pub async fn run_with_inspector(
    product: DocProduct,
    role: DocRole,
    args: &[String],
    env: &EnvMap,
    handler: &dyn CommandHandler,
    opener: &dyn noko_oauth::BrowserOpener,
    inspector: &dyn GrantInspector,
) -> Response {
    if args.is_empty() || args[0] == "--help" {
        return Response {
            output: format!(
                "Google Documents commands:\n{}",
                catalog::commands(product, role).join("\n")
            ),
            exit_code: 0,
        };
    }
    if args[0] == "--version" {
        return Response {
            output: env!("CARGO_PKG_VERSION").to_owned(),
            exit_code: 0,
        };
    }
    #[cfg(feature = "loopback-test")]
    if env
        .get("NOKO_GDOCS_TEST_LOOPBACK")
        .is_some_and(|origin| !is_test_loopback(origin))
    {
        return fail("VALIDATION_ERROR: invalid Google Documents loopback URL", 2);
    }
    if args.len() < 2 {
        return fail("INVALID_ARGUMENT", 2);
    }
    if args[0] == "auth" {
        if args.len() != 2 {
            return fail("INVALID_ARGUMENT", 2);
        }
        let action = args[1].as_str();
        if !["login", "logout", "refresh", "status"].contains(&action) {
            return fail("INVALID_ARGUMENT", 2);
        }
        if action == "status" {
            return match auth::credential(env, product, role) {
                Ok(_) => Response {
                    output: "authenticated".into(),
                    exit_code: 0,
                },
                Err(auth::CredentialError::Invalid) => fail("INVALID_ARGUMENT", 2),
                Err(auth::CredentialError::Missing) => {
                    match auth_flow::access_token(env, product, role, false).await {
                        Ok(_) => Response {
                            output: "authenticated".into(),
                            exit_code: 0,
                        },
                        Err(_) => fail("AUTH_REQUIRED", 4),
                    }
                }
            };
        }
        return match auth_flow::run(action, env, product, role, opener, false).await {
            Ok(()) => Response {
                output: format!("auth {action} complete"),
                exit_code: 0,
            },
            Err(_) => fail("AUTH_REQUIRED", 4),
        };
    }
    let command = format!("{} {}", args[0], args[1]);
    if let Err(error) = catalog::authorize_command(product, role, &command) {
        return fail(error.as_str(), error.exit_code());
    }
    let mut flags = BTreeMap::new();
    let mut index = 2;
    while index < args.len() {
        let Some(name) = args[index].strip_prefix("--") else {
            return fail("INVALID_ARGUMENT", 2);
        };
        if !catalog::flags(&command).contains(&name) {
            return if name == "base-url" {
                fail("INVALID_ARGUMENT: unsupported --base-url", 2)
            } else {
                fail("INVALID_ARGUMENT", 2)
            };
        }
        let boolean = [
            "acknowledge-broad-access",
            "acknowledge-permanent-delete",
            "confirm-clear",
            "dry-run",
            "keep-forever",
            "overwrite",
            "page-all",
            "publish",
        ]
        .contains(&name);
        index += 1;
        let value = if boolean {
            None
        } else {
            if index >= args.len() || args[index].starts_with("--") {
                return fail("INVALID_ARGUMENT", 2);
            }
            let value = Some(args[index].clone());
            index += 1;
            value
        };
        if flags.insert(name.to_owned(), value).is_some() {
            return fail("INVALID_ARGUMENT", 2);
        }
    }
    if flags.contains_key("dry-run") {
        if let Err(error) = handler.validate(&command, &flags) {
            let exit = if error == "INVALID_ARGUMENT" { 2 } else { 5 };
            return fail(&error, exit);
        }
        let mut output = serde_json::json!({"dryRun": true, "command": command});
        output.sort_all_objects();
        return Response {
            output: output.to_string(),
            exit_code: 0,
        };
    }
    let credential = match auth::credential(env, product, role) {
        Ok(token) => token,
        Err(auth::CredentialError::Missing) => {
            match auth_flow::access_token(env, product, role, false).await {
                Ok(token) => token.expose_secret().to_owned(),
                Err(_) => return fail("AUTH_REQUIRED", 4),
            }
        }
        Err(auth::CredentialError::Invalid) => return fail("INVALID_ARGUMENT", 2),
    };
    if auth::is_supplied(env, product) {
        match inspector
            .inspect(&credential, noko_plugin_gdocs_core::scope(product, role))
            .await
        {
            Ok(true) => {}
            Ok(false) => return fail("SCOPE_MISMATCH", 4),
            Err(()) => return fail("GRANT_INSPECTION_FAILED", 4),
        }
    }
    match handler.handle(&command, &flags, &credential, env).await {
        Ok(output) => match scrub_output(&output, &credential) {
            Ok(output) => Response {
                output,
                exit_code: 0,
            },
            Err(_) => redaction_failure(&credential),
        },
        Err(error) => {
            if error == "REDACTION_FAILURE" {
                return redaction_failure(&credential);
            }
            let exit = match error.as_str() {
                "FORBIDDEN_COMMAND"
                | "INVALID_ARGUMENT"
                | "INPUT_TOO_LARGE"
                | "UNSUPPORTED_DOCUMENT" => 2,
                "STALE_REMOTE_STATE" => 3,
                "AUTH_REQUIRED" | "GRANT_INSPECTION_FAILED" | "SCOPE_MISMATCH" => 4,
                _ => 5,
            };
            match scrub_output(&error, &credential) {
                Ok(error) => fail(&error, exit),
                Err(_) => redaction_failure(&credential),
            }
        }
    }
}

/// Compatibility wrapper for callers without a provider implementation.
#[must_use]
pub fn run(product: DocProduct, role: DocRole, args: &[String], env: &EnvMap) -> Response {
    match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(runtime) => {
            runtime.block_on(run_with_env(product, role, args, env, &UnavailableHandler))
        }
        Err(_) => fail("COMMAND_UNAVAILABLE", 5),
    }
}

/// Validate the origin used by an explicitly enabled loopback integration build.
#[cfg(feature = "loopback-test")]
pub fn is_test_loopback(origin: &str) -> bool {
    noko_httpx::validate_endpoint(origin).is_ok_and(|url| {
        url.scheme() == "http"
            && url.username().is_empty()
            && url.password().is_none()
            && url.path() == "/"
            && url.query().is_none()
            && url.fragment().is_none()
            && url
                .host_str()
                .and_then(|host| {
                    host.trim_matches(['[', ']'])
                        .parse::<std::net::IpAddr>()
                        .ok()
                })
                .is_some_and(|ip| ip.is_loopback())
    })
}

#[cfg(test)]
mod tests {
    proptest::proptest! {
        #[test]
        fn generated_boundary_scrubs_overlapping_adjacent_and_repeated_credentials(
            part in "[a-z]{3,8}"
        ) {
            let secret = format!("{part}{part}");
            let input = serde_json::json!({"value": format!("prefix {part}{part}{part} {secret}{secret} suffix")}).to_string();
            let clean = super::scrub_output(&input, &secret).expect("safe JSON response");
            proptest::prop_assert!(!clean.contains(&secret));
            proptest::prop_assert!(clean.contains("[REDACTED]"));
            for scalar in ["null", "0", "1"] {
                let input = serde_json::json!({"value": format!("prefix {scalar}{scalar} suffix")}).to_string();
                let clean = super::scrub_output(&input, scalar).expect("safe scalar in string");
                proptest::prop_assert!(!clean.contains(scalar));
                let bare = format!(r#"{{"value":{scalar}}}"#);
                proptest::prop_assert!(super::scrub_output(&bare, scalar).is_err());
            }
        }
    }
    use super::*;

    #[cfg(feature = "loopback-test")]
    #[test]
    fn test_origin_requires_an_http_loopback_ip_without_url_extras() {
        for origin in ["http://127.0.0.1:8080/", "http://[::1]:8080/"] {
            assert!(is_test_loopback(origin), "{origin}");
        }
        for origin in [
            "https://127.0.0.1:8080/",
            "http://localhost:8080/",
            "http://example.invalid/",
            "http://@127.0.0.1:8080/",
            "http://user@127.0.0.1:8080/",
            "http://127.0.0.1:8080/path",
            "http://127.0.0.1:8080/?x=1",
            "http://127.0.0.1:8080/#fragment",
        ] {
            assert!(!is_test_loopback(origin), "{origin}");
        }
    }

    #[tokio::test]
    async fn grant_inspection_rejects_unsafe_endpoints_before_dispatch() {
        let server = wiremock::MockServer::start().await;
        wiremock::Mock::given(wiremock::matchers::method("GET"))
            .respond_with(wiremock::ResponseTemplate::new(200))
            .expect(0)
            .mount(&server)
            .await;
        for endpoint in [
            format!("{}?credential=other", server.uri()),
            format!("{}#fragment", server.uri()),
            server.uri().replace("127.0.0.1", "localhost"),
            "http://example.invalid/".to_owned(),
        ] {
            assert!(
                inspect_grant_at(&endpoint, "synthetic-token", "scope")
                    .await
                    .is_err()
            );
        }
    }

    #[tokio::test]
    async fn grant_inspection_uses_bounded_loopback_tokeninfo_response() {
        use wiremock::{
            Mock, MockServer, ResponseTemplate,
            matchers::{method, path, query_param},
        };
        let server = MockServer::start().await;
        let scope = noko_plugin_gdocs_core::scope(DocProduct::Docs, DocRole::Reader);
        let mock = Mock::given(method("GET"))
            .and(path("/tokeninfo"))
            .and(query_param("access_token", "synthetic-token"))
            .respond_with(
                ResponseTemplate::new(200).set_body_json(serde_json::json!({"scope":scope})),
            )
            .expect(2)
            .mount_as_scoped(&server)
            .await;
        let endpoint = format!("{}/tokeninfo", server.uri());
        assert_eq!(
            inspect_grant_at(&endpoint, "synthetic-token", scope).await,
            Ok(true)
        );
        assert_eq!(
            inspect_grant_at(&endpoint, "synthetic-token", "ungranted").await,
            Ok(false)
        );
        drop(mock);
        Mock::given(method("GET"))
            .and(path("/tokeninfo"))
            .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({})))
            .expect(1)
            .mount(&server)
            .await;
        assert!(
            inspect_grant_at(&endpoint, "synthetic-token", scope)
                .await
                .is_err()
        );
    }

    #[test]
    fn parsing_rejects_malformed_flags_and_auth_arguments() {
        for args in [
            vec!["files", "list", "--unknown"],
            vec!["files", "list", "positional"],
            vec!["document", "get", "--document-id"],
            vec!["document", "get", "--document-id", "--dry-run"],
            vec!["files", "list", "--dry-run", "--dry-run"],
            vec!["auth"],
            vec!["auth", "invalid"],
            vec!["auth", "status", "extra"],
        ] {
            let product = if args[0] == "document" {
                DocProduct::Docs
            } else {
                DocProduct::Drive
            };
            let response = run(
                product,
                DocRole::Reader,
                &args.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>(),
                &EnvMap::new(),
            );
            assert_eq!(
                response,
                Response {
                    output: "INVALID_ARGUMENT".into(),
                    exit_code: 2
                },
                "{args:?}"
            );
        }
        let response = run(
            DocProduct::Drive,
            DocRole::Reader,
            &["files".into(), "list".into(), "--dry-run".into()],
            &EnvMap::new(),
        );
        assert_eq!(response.exit_code, 5);
        assert_eq!(response.output, "COMMAND_UNAVAILABLE");
    }

    #[test]
    fn missing_credentials_return_auth_required() {
        let root = tempfile::tempdir().unwrap();
        let env = EnvMap::from([
            ("HOME".into(), root.path().to_string_lossy().into_owned()),
            (
                "XDG_STATE_HOME".into(),
                root.path().to_string_lossy().into_owned(),
            ),
        ]);
        let response = run(
            DocProduct::Drive,
            DocRole::Reader,
            &["files".into(), "list".into()],
            &env,
        );
        assert_eq!(
            response,
            Response {
                output: "AUTH_REQUIRED".into(),
                exit_code: 4
            }
        );
    }
    #[test]
    fn forbidden_commands_fail_before_any_provider() {
        let args = vec!["document".into(), "get".into()];
        let response = run(DocProduct::Docs, DocRole::Writer, &args, &EnvMap::new());
        assert_eq!(response.output, "FORBIDDEN_COMMAND");
        assert_eq!(response.exit_code, 2);
    }
    #[tokio::test]
    async fn dry_run_serializes_feature_off_key_order() {
        struct ValidatingHandler;
        impl CommandHandler for ValidatingHandler {
            fn validate(
                &self,
                _: &str,
                _: &BTreeMap<String, Option<String>>,
            ) -> Result<(), String> {
                Ok(())
            }

            fn handle<'a>(
                &'a self,
                _: &'a str,
                _: &'a BTreeMap<String, Option<String>>,
                _: &'a str,
                _: &'a EnvMap,
            ) -> Pin<Box<dyn Future<Output = Result<String, String>> + 'a>> {
                panic!("dry run must not dispatch")
            }
        }
        let args = vec!["files".into(), "list".into(), "--dry-run".into()];
        let response = run_with_env(
            DocProduct::Drive,
            DocRole::Reader,
            &args,
            &EnvMap::new(),
            &ValidatingHandler,
        )
        .await;
        assert_eq!(response.exit_code, 0);
        assert_eq!(response.output, r#"{"command":"files list","dryRun":true}"#);
    }

    #[test]
    fn dry_run_is_local_and_checks_flags() {
        let args = vec!["files".into(), "list".into(), "--dry-run".into()];
        let response = run(DocProduct::Drive, DocRole::Reader, &args, &EnvMap::new());
        assert_eq!(response.exit_code, 5);
        assert_eq!(response.output, "COMMAND_UNAVAILABLE");
    }
    #[tokio::test]
    async fn handler_output_uses_resolved_credential_and_fails_closed() {
        struct Echo;
        impl CommandHandler for Echo {
            fn handle<'a>(
                &'a self,
                _: &'a str,
                _: &'a BTreeMap<String, Option<String>>,
                credential: &'a str,
                _: &'a EnvMap,
            ) -> Pin<Box<dyn Future<Output = Result<String, String>> + 'a>> {
                Box::pin(async move {
                    Ok(
                        serde_json::json!({"value": format!("before {credential} after")})
                            .to_string(),
                    )
                })
            }
        }
        struct Allow;
        impl GrantInspector for Allow {
            fn inspect<'a>(
                &'a self,
                _: &'a str,
                _: &'a str,
            ) -> Pin<Box<dyn Future<Output = Result<bool, ()>> + 'a>> {
                Box::pin(async { Ok(true) })
            }
        }
        let opener = noko_oauth::PlatformBrowserOpener {
            spawner: noko_oauth::TokioProcessSpawner,
            clock: Box::new(noko_clock::SystemClock),
        };
        for (token, expected) in [("synthetic-token", 0), ("REDACTED", 2)] {
            let env = EnvMap::from([("NOKO_GOOGLE_DRIVE_ACCESS_TOKEN".into(), token.into())]);
            let result = run_with_inspector(
                DocProduct::Drive,
                DocRole::Reader,
                &["files".into(), "list".into()],
                &env,
                &Echo,
                &opener,
                &Allow,
            )
            .await;
            assert_eq!(result.exit_code, expected);
            assert!(!result.output.contains(token));
            if expected == 0 {
                assert!(result.output.contains("[REDACTED]"));
            }
        }
    }

    #[tokio::test]
    async fn handler_input_errors_keep_their_exit_code() {
        struct Invalid;
        impl CommandHandler for Invalid {
            fn handle<'a>(
                &'a self,
                _: &'a str,
                _: &'a BTreeMap<String, Option<String>>,
                _: &'a str,
                _: &'a EnvMap,
            ) -> Pin<Box<dyn Future<Output = Result<String, String>> + 'a>> {
                Box::pin(async { Err("INVALID_ARGUMENT".into()) })
            }
        }
        let env = EnvMap::from([("NOKO_GOOGLE_DRIVE_ACCESS_TOKEN".into(), "synthetic".into())]);
        struct Inspector(Result<bool, ()>);
        impl GrantInspector for Inspector {
            fn inspect<'a>(
                &'a self,
                _: &'a str,
                _: &'a str,
            ) -> Pin<Box<dyn Future<Output = Result<bool, ()>> + 'a>> {
                Box::pin(async move { self.0 })
            }
        }
        let opener = noko_oauth::PlatformBrowserOpener {
            spawner: noko_oauth::TokioProcessSpawner,
            clock: Box::new(noko_clock::SystemClock),
        };
        for (inspection, expected) in [
            (Ok(false), "SCOPE_MISMATCH"),
            (Err(()), "GRANT_INSPECTION_FAILED"),
        ] {
            let result = run_with_inspector(
                DocProduct::Drive,
                DocRole::Reader,
                &["files".into(), "list".into()],
                &env,
                &Invalid,
                &opener,
                &Inspector(inspection),
            )
            .await;
            assert_eq!(result.output, expected);
            assert_eq!(result.exit_code, 4);
        }
        let result = run_with_inspector(
            DocProduct::Drive,
            DocRole::Reader,
            &["files".into(), "list".into()],
            &env,
            &Invalid,
            &opener,
            &Inspector(Ok(true)),
        )
        .await;
        assert_eq!(result.exit_code, 2);
    }
}
