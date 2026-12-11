#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

use std::{collections::BTreeMap, future::Future, pin::Pin};

use noko_tool_kit::{EnvMap, RunResult};

mod operation_poll;

pub use bytes;
pub use http;
pub use serde_json;

/// Select an explicit or stored credential and refresh it directly through the Google OAuth client.
pub async fn access_token(
    env: &EnvMap,
    tier: Tier,
) -> Result<noko_google_auth::SecretString, String> {
    access_token_with_oauth(env, tier, noko_google_auth::OAuthClient::default(), false).await
}

/// Force a refresh of the selected credential without exposing its contents.
pub async fn refresh_credential(env: &EnvMap) -> Result<(), String> {
    access_token_with_oauth(
        env,
        Tier::Auth,
        noko_google_auth::OAuthClient::default(),
        true,
    )
    .await
    .map(|_| ())
}

/// Resolve a credential using an injected OAuth transport.
pub async fn access_token_with_oauth(
    env: &EnvMap,
    tier: Tier,
    oauth: noko_google_auth::OAuthClient,
    force: bool,
) -> Result<noko_google_auth::SecretString, String> {
    use noko_google_auth::{
        SecretString,
        bootstrap::Bootstrap,
        client_config::{OAuthClientConfig, validate_full_client},
        env::{self, ClientSource},
        gcloud::TokioProcessRunner,
        product::{GoogleProduct, GoogleRole, scopes_for},
        storage::{FsafePrivateStorage, PrivateStorage},
    };
    use noko_plugin_gservice_core::credentials::{CredentialSelection, ServiceCredentialProvider};
    use std::{
        path::{Path, PathBuf},
        sync::Arc,
    };

    let storage = Arc::new(FsafePrivateStorage::default());
    let explicit = env::explicit_credential(env, GoogleProduct::Service, None)
        .map_err(|_| "Authentication required")?
        .is_some();
    let (canonical, legacy, revoked) = if explicit {
        (PathBuf::new(), PathBuf::new(), false)
    } else {
        let bootstrap = Bootstrap::resolve(
            GoogleProduct::Service,
            "cloud",
            None,
            None,
            env,
            FsafePrivateStorage::default(),
            TokioProcessRunner,
        )
        .map_err(|_| "Authentication required")?;
        let legacy = env::legacy_xdg_directory(env, GoogleProduct::Service, true)
            .map_err(|_| "Authentication required")?
            .join("token.json");
        let revoked = storage
            .exists(&bootstrap.profile_dir.join("token.revoked"))
            .map_err(|_| "Authentication required")?;
        (bootstrap.profile_dir.join("token.json"), legacy, revoked)
    };
    let (client_id, client_secret) =
        match env::oauth_client_source(env, GoogleProduct::Service, None)
            .map_err(|_| "Authentication required")?
        {
            Some(source) => {
                let bytes = match source {
                    ClientSource::Json(value) => value.as_bytes().to_vec(),
                    ClientSource::Path(value) => storage
                        .read(Path::new(value))
                        .map_err(|_| "Authentication required")?,
                };
                match validate_full_client(&bytes).map_err(|_| "Authentication required")? {
                    OAuthClientConfig::Installed { client_id, .. } => {
                        (client_id, SecretString::new(""))
                    }
                    OAuthClientConfig::Web {
                        client_id,
                        client_secret,
                        ..
                    } => (client_id, client_secret),
                }
            }
            None => (String::new(), SecretString::new("")),
        };
    let role = match tier {
        Tier::Reader => GoogleRole::Reader,
        Tier::Writer => GoogleRole::Writer,
        Tier::Deleter => GoogleRole::Deleter,
        Tier::Admin => GoogleRole::Admin,
        Tier::Auth => GoogleRole::Auth,
    };
    let scope = scopes_for(GoogleProduct::Service, role, None)
        .ok_or("Authentication required")?
        .join(" ");
    let provider = ServiceCredentialProvider::select(
        env,
        None,
        CredentialSelection {
            storage,
            canonical,
            legacy,
            revoked,
            client_id,
            client_secret,
            scope,
            oauth,
        },
    )
    .map_err(|_| "Authentication required")?;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(|_| "Authentication required")?
        .as_secs();
    provider
        .token(force, now, tokio_util::sync::CancellationToken::new())
        .await
        .map_err(|error| {
            if let Some(detail) = error.envelope_detail() {
                let mut value =
                    serde_json::json!({"error":{"code":"AUTH_REQUIRED","details":detail}});
                value.sort_all_objects();
                value.to_string()
            } else {
                "Authentication required".to_owned()
            }
        })
}

/// Get a required valued flag.
pub fn required<'a>(
    flags: &'a BTreeMap<String, Option<String>>,
    key: &str,
) -> Result<&'a str, &'static str> {
    flags
        .get(key)
        .and_then(Option::as_deref)
        .ok_or("Missing required flag")
}

/// Check that every flag belongs to the command.
pub fn check_allowed(
    flags: &BTreeMap<String, Option<String>>,
    allowed: &[&str],
) -> Result<(), &'static str> {
    if flags.keys().all(|key| allowed.contains(&key.as_str())) {
        Ok(())
    } else {
        Err("Unknown flag")
    }
}

/// Make exactly one request, refusing redirects and bounding the response body.
pub async fn dispatch(request: http::Request<bytes::Bytes>, token: &str) -> Result<String, String> {
    dispatch_detailed(request, token).await
}

/// Dispatch a request and retain the operation name when polling is inconclusive.
pub async fn dispatch_detailed(
    request: http::Request<bytes::Bytes>,
    token: &str,
) -> Result<String, String> {
    let project = operation_poll::is_service_mutation(&request)
        .then(|| {
            request
                .uri()
                .path()
                .strip_prefix("/v1/projects/")
                .and_then(|path| path.split('/').next())
                .map(str::to_owned)
        })
        .flatten();
    let result = dispatch_once(request, token).await.map_err(str::to_owned)?;
    if let Some(project) = project {
        operation_poll::finish_for_project(
            &result,
            token,
            &project,
            &noko_clock::SystemClock,
            |request| async move { dispatch_once(request, token).await },
        )
        .await
    } else {
        Ok(result)
    }
}

async fn dispatch_once(
    request: http::Request<bytes::Bytes>,
    token: &str,
) -> Result<String, &'static str> {
    use noko_httpx::HttpDoer;
    let mutation = operation_poll::is_service_mutation(&request);
    let client = noko_httpx::HttpxClient::new(noko_httpx::ClientOptions {
        redirect: noko_httpx::RedirectPolicy::RefuseRedirects,
        ..Default::default()
    });
    let cancel = tokio_util::sync::CancellationToken::new();
    let response = client
        .execute(request, &cancel)
        .await
        .map_err(|_| "Provider request failed")?;
    let status = response.status();
    let body = noko_httpx::read_body(response, 1_048_576).await;
    process_response(status, body.as_deref().map_err(|_| ()), token, mutation)
}

fn process_response(
    status: http::StatusCode,
    body: Result<&[u8], ()>,
    token: &str,
    mutation: bool,
) -> Result<String, &'static str> {
    let response_error = |message| {
        if mutation && status.is_success() {
            r#"{"error_class":"outcome_unknown"}"#
        } else {
            message
        }
    };
    let body = body.map_err(|_| response_error("Provider response failed"))?;
    if !status.is_success() {
        return Err(if status.as_u16() == 429 {
            "Rate limited"
        } else if status.is_server_error() {
            "Provider error"
        } else {
            "Provider rejected request"
        });
    }
    let mut value: serde_json::Value =
        serde_json::from_slice(body).map_err(|_| response_error("Invalid provider response"))?;
    value.sort_all_objects();
    let serialized =
        serde_json::to_string(&value).map_err(|_| response_error("Invalid provider response"))?;
    scrub_token(&serialized, token)
        .map_err(|_| response_error("Provider response redaction failed"))
}

fn scrub_token(value: &str, token: &str) -> Result<String, noko_redact::RedactionFailure> {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    redactor.register_exact_secret(token);
    let output = redactor.scrub_json_response(value)?;
    let original: serde_json::Value =
        serde_json::from_str(value).map_err(|_| noko_redact::RedactionFailure)?;
    let redacted: serde_json::Value =
        serde_json::from_str(&output).map_err(|_| noko_redact::RedactionFailure)?;
    if json_shape(&original) != json_shape(&redacted) {
        return Err(noko_redact::RedactionFailure);
    }
    Ok(output)
}

// Redacting distinct keys to the same marker must not silently discard values.
#[derive(Eq, Ord, PartialEq, PartialOrd)]
enum JsonShape {
    Scalar,
    Array(Vec<JsonShape>),
    Object(Vec<JsonShape>),
}

fn json_shape(value: &serde_json::Value) -> JsonShape {
    match value {
        serde_json::Value::Array(values) => {
            JsonShape::Array(values.iter().map(json_shape).collect())
        }
        serde_json::Value::Object(values) => {
            let mut shapes: Vec<_> = values.values().map(json_shape).collect();
            shapes.sort_unstable();
            JsonShape::Object(shapes)
        }
        _ => JsonShape::Scalar,
    }
}

/// Compile-time binary capability selection.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Tier {
    Auth,
    Reader,
    Writer,
    Deleter,
    Admin,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Operation {
    Auth,
    Read,
    Write,
    Delete,
    BillingAdmin,
}

impl Tier {
    fn allows(self, op: Operation) -> bool {
        matches!(
            (self, op),
            (Self::Auth, Operation::Auth)
                | (Self::Reader | Self::Admin, Operation::Read)
                | (Self::Writer, Operation::Write)
                | (Self::Deleter, Operation::Delete)
                | (Self::Admin, Operation::BillingAdmin)
        )
    }

    fn name(self) -> &'static str {
        match self {
            Self::Auth => "noko-google-service-auth",
            Self::Reader => "noko-google-service-reader",
            Self::Writer => "noko-google-service-writer",
            Self::Deleter => "noko-google-service-deleter",
            Self::Admin => "noko-google-service-admin",
        }
    }
}

fn operation(args: &[String]) -> Option<Operation> {
    let words: Vec<&str> = args
        .iter()
        .take_while(|arg| !arg.starts_with('-'))
        .map(String::as_str)
        .collect();
    match words.as_slice() {
        [
            "auth" | "oauth",
            "status" | "login" | "refresh" | "logout" | "revoke",
        ] => Some(Operation::Auth),
        ["services", "list" | "get"]
        | ["operations", "get"]
        | ["iam", "permissions", "test"]
        | ["api-keys", "list" | "get"]
        | ["billing", "accounts", "list" | "get"]
        | ["billing", "projects", "get"]
        | ["quotas", "limits" | "usage" | "overrides", "list"] => Some(Operation::Read),
        ["projects", "create"]
        | ["services", "enable" | "disable" | "batch-enable"]
        | ["api-keys", "create" | "restrict" | "get-key-string"]
        | ["quotas", "overrides", "create" | "update"] => Some(Operation::Write),
        ["projects" | "api-keys", "delete" | "undelete"] | ["quotas", "overrides", "delete"] => {
            Some(Operation::Delete)
        }
        ["billing", "projects", "link" | "unlink", "plan" | "apply"] => {
            Some(Operation::BillingAdmin)
        }
        _ => None,
    }
}

/// Parse valued flags and the valueless `--no-browser` flag, rejecting duplicates.
pub fn parse_flags(args: &[String]) -> Result<BTreeMap<String, Option<String>>, &'static str> {
    let mut result = BTreeMap::new();
    let mut index = 0;
    while index < args.len() {
        let arg = &args[index];
        let (name, inline) = arg
            .split_once('=')
            .map_or((arg.as_str(), None), |(k, v)| (k, Some(v)));
        if !name.starts_with("--") || name.len() == 2 {
            return Err("Expected a flag");
        }
        let value = if name == "--no-browser" {
            if inline.is_some() {
                return Err("Flag does not take a value");
            }
            None
        } else if let Some(value) = inline {
            Some(value.to_owned())
        } else {
            index += 1;
            Some(
                args.get(index)
                    .filter(|v| !v.starts_with("--"))
                    .ok_or("Flag requires a value")?
                    .clone(),
            )
        };
        if value
            .as_deref()
            .is_some_and(|v| v.is_empty() || v.starts_with("--"))
            || result.insert(name.to_owned(), value).is_some()
        {
            return Err("Invalid or duplicate flag");
        }
        index += 1;
    }
    Ok(result)
}

/// Parse a quota override value, where -1 denotes an unlimited value.
pub fn parse_quota_value(value: &str) -> Result<i64, &'static str> {
    let value = value.parse::<i64>().map_err(|_| "Invalid quota value")?;
    if value < -1 {
        Err("Invalid quota value")
    } else {
        Ok(value)
    }
}

/// An implementation linked only into the corresponding tier binary.
pub trait TierHandler {
    /// Return credentials held by this handler for response redaction.
    fn credentials(&self) -> Vec<&str>;

    fn handle<'a>(
        &'a self,
        args: &'a [String],
        env: &'a EnvMap,
    ) -> Pin<Box<dyn Future<Output = Result<String, String>> + 'a>>;
}

/// Fail-closed handler used when a tier's operation implementation is unavailable.
pub struct UnavailableHandler;

impl TierHandler for UnavailableHandler {
    fn credentials(&self) -> Vec<&str> {
        vec![]
    }
    fn handle<'a>(
        &'a self,
        _: &'a [String],
        _: &'a EnvMap,
    ) -> Pin<Box<dyn Future<Output = Result<String, String>> + 'a>> {
        Box::pin(async { Err("Command is not yet available".into()) })
    }
}

fn failure(message: &str, exit_code: i32) -> RunResult {
    RunResult {
        stdout: Vec::new(),
        stderr: format!("{message}\n").into_bytes(),
        exit_code,
    }
}

fn scrub_handler_output(
    output: &str,
    env: &EnvMap,
    credentials: &[&str],
) -> Result<String, noko_redact::RedactionFailure> {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    for credential in credentials {
        redactor.register_exact_secret(*credential);
    }
    for (name, value) in env {
        if ((name.starts_with("NOKO_GOOGLE_SERVICE_")
            || name.starts_with("GOOGLE_SERVICE_GATEWAY_"))
            && name.ends_with("ACCESS_TOKEN"))
            || name == "NOKO_GOOGLE_SERVICE_BILLING_PLAN_KEY"
        {
            redactor.register_exact_secret(value);
        }
    }
    if serde_json::from_str::<serde_json::Value>(output).is_ok() {
        redactor.scrub_json_response(output)
    } else {
        redactor.scrub_response(output)
    }
}

/// Run a command using only the supplied environment snapshot.
/// If response redaction fails, the response is suppressed and exit code 2 is returned.
pub async fn run_with_env(
    args: &[String],
    env: &EnvMap,
    tier: Tier,
    handler: &dyn TierHandler,
) -> RunResult {
    if matches!(args, [arg] if arg == "--help") || args.is_empty() {
        return RunResult {
            stdout: format!("{}: Google Service commands\n", tier.name()).into_bytes(),
            stderr: Vec::new(),
            exit_code: 0,
        };
    }
    if matches!(args, [arg] if arg == "--version") {
        return RunResult {
            stdout: format!("{}\n", noko_buildinfo::format_version(tier.name())).into_bytes(),
            stderr: Vec::new(),
            exit_code: 0,
        };
    }
    let Some(op) = operation(args) else {
        return failure("Unknown command", 2);
    };
    if !tier.allows(op) {
        return failure("Command is not permitted for this tier", 5);
    }
    if tier == Tier::Writer
        && args.first().is_some_and(|a| a == "projects")
        && args.get(1).is_some_and(|a| a == "create")
        && args
            .iter()
            .any(|a| a == "--billing-account" || a.starts_with("--billing-account="))
    {
        return failure("Use noko-google-service-admin for billing", 2);
    }
    match handler.handle(args, env).await {
        Ok(output) => match scrub_handler_output(&output, env, &handler.credentials()) {
            Ok(output) => RunResult {
                stdout: format!("{output}\n").into_bytes(),
                stderr: Vec::new(),
                exit_code: 0,
            },
            Err(_) => failure("Response redaction failed", 2),
        },
        Err(message) => {
            let code = if serde_json::from_str::<serde_json::Value>(&message).is_ok() {
                3
            } else {
                2
            };
            match scrub_handler_output(&message, env, &handler.credentials()) {
                Ok(message) => failure(&message, code),
                Err(_) => failure("Response redaction failed", 2),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    #[tokio::test]
    async fn injected_handler_output_scrubs_explicit_access_token() {
        struct Echo;
        impl TierHandler for Echo {
            fn credentials(&self) -> Vec<&str> {
                vec![]
            }
            fn handle<'a>(
                &'a self,
                _: &'a [String],
                _: &'a EnvMap,
            ) -> Pin<Box<dyn Future<Output = Result<String, String>> + 'a>> {
                Box::pin(async { Ok(r#"{"value":"prefix secret-token suffix"}"#.into()) })
            }
        }
        let env = EnvMap::from([(
            "NOKO_GOOGLE_SERVICE_ACCESS_TOKEN".into(),
            "secret-token".into(),
        )]);
        let args = ["services", "list"].map(str::to_owned);
        let result = run_with_env(&args, &env, Tier::Reader, &Echo).await;
        assert_eq!(result.exit_code, 0);
        assert!(
            !String::from_utf8(result.stdout)
                .unwrap()
                .contains("secret-token")
        );
        let env = EnvMap::from([("GOOGLE_SERVICE_GATEWAY_ACCESS_TOKEN".into(), "null".into())]);
        assert_eq!(
            scrub_handler_output(r#"{"value":null}"#, &env, &[]),
            Err(noko_redact::RedactionFailure)
        );
    }

    #[tokio::test]
    async fn injected_handler_credentials_are_scrubbed_from_success_and_error() {
        struct Echo {
            fail: bool,
            access_token: String,
            refresh_token: String,
        }
        impl TierHandler for Echo {
            fn credentials(&self) -> Vec<&str> {
                vec![&self.access_token, &self.refresh_token]
            }
            fn handle<'a>(
                &'a self,
                _: &'a [String],
                _: &'a EnvMap,
            ) -> Pin<Box<dyn Future<Output = Result<String, String>> + 'a>> {
                Box::pin(async move {
                    let output = format!("{} {}", self.access_token, self.refresh_token);
                    if self.fail { Err(output) } else { Ok(output) }
                })
            }
        }
        for fail in [false, true] {
            let handler = Echo {
                fail,
                access_token: "access-secret".into(),
                refresh_token: "refresh-secret".into(),
            };
            let args = ["services", "list"].map(str::to_owned);
            let result = run_with_env(&args, &EnvMap::new(), Tier::Reader, &handler).await;
            assert_eq!(result.exit_code, if fail { 2 } else { 0 });
            let output = String::from_utf8([result.stdout, result.stderr].concat()).unwrap();
            assert!(!output.contains("access-secret"));
            assert!(!output.contains("refresh-secret"));
        }
    }

    #[test]
    fn serialized_scrub_fails_closed_for_destructive_tokens() {
        for token in ["\"", ":", "0", "null", "REDACTED"] {
            let value = serde_json::json!({"value": token}).to_string();
            let result = scrub_token(&value, token);
            if let Ok(output) = result {
                assert!(!output.contains(token));
                assert!(serde_json::from_str::<serde_json::Value>(&output).is_ok());
                assert_eq!(scrub_token(&output, token).unwrap(), output);
            }
        }
    }

    #[test]
    fn provider_response_sorts_nested_json_bytes() {
        let body = br#"{"z":{"y":1,"a":2},"a":[{"z":3,"a":4}]}"#;
        let output = process_response(http::StatusCode::OK, Ok(body), "unrelated-token", false)
            .expect("valid provider response");
        assert_eq!(output, r#"{"a":[{"a":4,"z":3}],"z":{"a":2,"y":1}}"#);
    }

    #[test]
    fn committed_mutation_response_failures_are_unknown() {
        let success = http::StatusCode::OK;
        for body in [Err(()), Ok(&b"not json"[..]), Ok(&b"{\"value\":0}"[..])] {
            let error = process_response(success, body, "0", true).unwrap_err();
            let value: serde_json::Value = serde_json::from_str(error).unwrap();
            assert_eq!(value["error_class"], "outcome_unknown");
        }
        assert_eq!(
            process_response(success, Ok(b"not json"), "token", false),
            Err("Invalid provider response")
        );
        assert_eq!(
            process_response(http::StatusCode::BAD_REQUEST, Ok(b"{}"), "token", true),
            Err("Provider rejected request")
        );
    }

    #[test]
    fn scrub_distinct_secret_key_spellings_never_loses_values() {
        let input = r#"{"secret":1,"s\u0065cret":2}"#;
        // These JSON spellings decode to the same key before redaction, so use
        // percent encoding to give the input two distinct decoded keys.
        let input = input.replace(r#"s\u0065cret"#, "s%65cret");
        if let Ok(output) = scrub_token(&input, "secret") {
            let value: serde_json::Value = serde_json::from_str(&output).unwrap();
            assert_eq!(value.as_object().unwrap().len(), 2);
            assert!(!output.contains("secret"));
            assert!(!output.contains("s%65cret"));
        }
    }

    #[test]
    fn scrub_handles_encoded_adjacent_and_repeated_tokens() {
        for token in ["secret", "a/b", "D]x"] {
            let value = serde_json::json!({"value": format!("{token}{token}")}).to_string();
            if let Ok(output) = scrub_token(&value, token) {
                assert!(!output.contains(token));
                assert_eq!(scrub_token(&output, token).unwrap(), output);
            }
        }
        let output = scrub_token(r#"{"value":"a%2Fb"}"#, "a/b").unwrap();
        assert!(!output.contains("a%2Fb"));
        assert!(scrub_token(r#"{"value":"REDACTED"}"#, "REDACTED").is_err());
        assert!(scrub_token(r#"{"value":0}"#, "0").is_err());
    }

    proptest::proptest! {
        #[test]
        fn generated_scrub_token_overlap_repetition_and_scalars(part in "[qxyz]{2,8}") {
            let token = format!("q{part}q");
            let input = serde_json::json!({"value": format!("prefix:{token}{token}{}:suffix", &token[1..])}).to_string();
            let output = scrub_token(&input, &token).expect("safe provider response");
            proptest::prop_assert!(!output.contains(&token));
            for scalar in ["null", "0", "1"] {
                let input = serde_json::json!({"value": format!("prefix:{scalar}{scalar}:suffix")}).to_string();
                let output = scrub_token(&input, scalar).expect("safe scalar string");
                proptest::prop_assert!(!output.contains(scalar));
            }
            let failure = scrub_token(r#"{"value":"REDACTED"}"#, "REDACTED");
            proptest::prop_assert!(failure.is_err());
        }
    }
    proptest::proptest! {
        #[test]
        fn shared_scrub_never_returns_reconstructed_token(token in "[a-z]{2,8}") {
            let input = serde_json::json!({"value": format!("{token}{token}{token}")}).to_string();
            if let Ok(output) = scrub_token(&input, &token) {
                proptest::prop_assert!(!output.contains(&token));
                proptest::prop_assert_eq!(scrub_token(&output, &token).unwrap(), output);
            }
        }
    }

    struct Counting(Cell<usize>);
    impl TierHandler for Counting {
        fn credentials(&self) -> Vec<&str> {
            vec![]
        }
        fn handle<'a>(
            &'a self,
            _: &'a [String],
            _: &'a EnvMap,
        ) -> Pin<Box<dyn Future<Output = Result<String, String>> + 'a>> {
            Box::pin(async move {
                self.0.set(self.0.get() + 1);
                Ok("ok".into())
            })
        }
    }
    #[tokio::test]
    async fn unauthorized_and_billing_attachment_stop_before_handler() {
        let handler = Counting(Cell::new(0));
        let env = EnvMap::new();
        let args = ["projects", "delete"].map(str::to_owned);
        assert_eq!(
            run_with_env(&args, &env, Tier::Writer, &handler)
                .await
                .exit_code,
            5
        );
        let args = ["projects", "create", "--billing-account=abc"].map(str::to_owned);
        assert_eq!(
            run_with_env(&args, &env, Tier::Writer, &handler)
                .await
                .exit_code,
            2
        );
        assert_eq!(handler.0.get(), 0);
    }
    #[test]
    fn strict_flags_and_quota() {
        assert!(parse_flags(&["--no-browser".into()]).is_ok());
        assert!(parse_flags(&["--a=x".into(), "--a=y".into()]).is_err());
        assert!(parse_flags(&["--a".into()]).is_err());
        assert!(parse_flags(&["--a".into(), "--other".into()]).is_err());
        assert!(parse_flags(&["--a=--other".into()]).is_err());
        assert_eq!(parse_quota_value("-1"), Ok(-1));
        assert!(parse_quota_value("-2").is_err());
    }

    #[tokio::test]
    async fn command_preserves_long_invalid_rapt_without_retry_or_secret_leaks() {
        use noko_oauth::{HttpTransport, OAuthError, TokenRequest, TokenResponse};
        use std::sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        };
        use tokio_util::sync::CancellationToken;
        struct Fake(AtomicUsize);
        impl HttpTransport for Fake {
            fn post_form<'a>(
                &'a self,
                _: TokenRequest,
                _: CancellationToken,
            ) -> Pin<Box<dyn Future<Output = Result<TokenResponse, OAuthError>> + Send + 'a>>
            {
                self.0.fetch_add(1, Ordering::SeqCst);
                Box::pin(async {
                    Ok(TokenResponse { status: 400, body: serde_json::json!({"error":"invalid_grant","error_subtype":"invalid_rapt","error_description":format!("{} refresh-secret client-secret", "x".repeat(2000))}).to_string().into_bytes() })
                })
            }
        }
        struct AuthHandler(Arc<Fake>);
        impl TierHandler for AuthHandler {
            fn credentials(&self) -> Vec<&str> {
                vec![]
            }
            fn handle<'a>(
                &'a self,
                _: &'a [String],
                env: &'a EnvMap,
            ) -> Pin<Box<dyn Future<Output = Result<String, String>> + 'a>> {
                Box::pin(async move {
                    let oauth = noko_google_auth::OAuthClient::new(
                        self.0.clone(),
                        "https://example.invalid/token",
                    );
                    access_token_with_oauth(env, Tier::Reader, oauth, false).await?;
                    panic!("downstream operation must not execute")
                })
            }
        }
        let transport = Arc::new(Fake(AtomicUsize::new(0)));
        let env = EnvMap::from([
            ("NOKO_GOOGLE_SERVICE_TOKEN_STORE_JSON".into(), r#"{"access_token":"old-token","refresh_token":"refresh-secret","expires_at":1}"#.into()),
            ("NOKO_GOOGLE_SERVICE_OAUTH_CLIENT_JSON".into(), r#"{"web":{"client_id":"id","client_secret":"client-secret","auth_uri":"https://accounts.google.com/o/oauth2/auth","token_uri":"https://oauth2.googleapis.com/token","redirect_uris":["http://127.0.0.1:8765/"]}}"#.into()),
        ]);
        let args = ["services", "list"].map(str::to_owned);
        let result = run_with_env(&args, &env, Tier::Reader, &AuthHandler(transport.clone())).await;
        assert_eq!(result.exit_code, 3);
        let text = String::from_utf8(result.stderr).unwrap();
        let error: serde_json::Value = serde_json::from_str(&text).unwrap();
        assert_eq!(error["error"]["code"], "AUTH_REQUIRED");
        assert_eq!(
            error["error"]["details"]["oauthErrorSubtype"],
            "invalid_rapt"
        );
        assert_eq!(error["error"]["details"]["automaticRetry"], false);
        assert!(!text.contains("refresh-secret") && !text.contains("client-secret"));
        assert_eq!(transport.0.load(Ordering::SeqCst), 1);
    }
}
