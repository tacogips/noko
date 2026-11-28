#![forbid(unsafe_code)]

use std::{collections::BTreeMap, future::Future, pin::Pin};

use noko_tool_kit::{EnvMap, RunResult};

pub use bytes;
pub use http;
pub use serde_json;

/// Select an explicit or stored credential and refresh it directly through the Google OAuth client.
pub async fn access_token(
    env: &EnvMap,
    tier: Tier,
) -> Result<noko_google_auth::SecretString, String> {
    access_token_with_oauth(env, tier, noko_google_auth::OAuthClient::default()).await
}

async fn access_token_with_oauth(
    env: &EnvMap,
    tier: Tier,
    oauth: noko_google_auth::OAuthClient,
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
        .token(false, now, tokio_util::sync::CancellationToken::new())
        .await
        .map_err(|error| {
            if let Some(detail) = error.envelope_detail() {
                serde_json::json!({"error":{"code":"AUTH_REQUIRED","details":detail}}).to_string()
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
pub async fn dispatch(
    request: http::Request<bytes::Bytes>,
    token: &str,
) -> Result<String, &'static str> {
    use noko_httpx::HttpDoer;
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
    let body = noko_httpx::read_body(response, 1_048_576)
        .await
        .map_err(|_| "Provider response failed")?;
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
        serde_json::from_slice(&body).map_err(|_| "Invalid provider response")?;
    scrub_token(&mut value, token);
    serde_json::to_string(&value).map_err(|_| "Invalid provider response")
}

fn scrub_token(value: &mut serde_json::Value, token: &str) {
    match value {
        serde_json::Value::String(text) => *text = text.replace(token, "[REDACTED]"),
        serde_json::Value::Array(values) => values.iter_mut().for_each(|v| scrub_token(v, token)),
        serde_json::Value::Object(map) => {
            let old = std::mem::take(map);
            for (key, mut item) in old {
                scrub_token(&mut item, token);
                map.insert(key.replace(token, "[REDACTED]"), item);
            }
        }
        _ => (),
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
    Read,
    Write,
    Delete,
    BillingAdmin,
}

impl Tier {
    fn allows(self, op: Operation) -> bool {
        matches!(
            (self, op),
            (Self::Reader | Self::Admin, Operation::Read)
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
        if value.as_deref() == Some("") || result.insert(name.to_owned(), value).is_some() {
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
    fn handle<'a>(
        &'a self,
        args: &'a [String],
        env: &'a EnvMap,
    ) -> Pin<Box<dyn Future<Output = Result<String, String>> + 'a>>;
}

/// Fail-closed handler used when a tier's operation implementation is unavailable.
pub struct UnavailableHandler;

impl TierHandler for UnavailableHandler {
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

/// Run a command using only the supplied environment snapshot.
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
    if args
        .first()
        .is_some_and(|arg| arg == "auth" || arg == "oauth")
    {
        return failure("Authentication command is not yet available", 2);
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
        Ok(output) => RunResult {
            stdout: format!("{output}\n").into_bytes(),
            stderr: Vec::new(),
            exit_code: 0,
        },
        Err(message) if serde_json::from_str::<serde_json::Value>(&message).is_ok() => {
            failure(&message, 3)
        }
        Err(message) => failure(&message, 2),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    struct Counting(Cell<usize>);
    impl TierHandler for Counting {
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
                    access_token_with_oauth(env, Tier::Reader, oauth).await?;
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
