use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

const MODULE: &str = "Plugins.Productivity.YoutubeOps";
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: MODULE,
        function: "collectAdmission",
        kind: AdapterKind::Direct {
            call: collect_admission,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "parseReadArgs",
        kind: AdapterKind::Direct {
            call: parse_read_args,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "concurrentRefreshCount",
        kind: AdapterKind::Relational {
            call: concurrent_refresh_count,
            relation: refresh_count_relation,
            why: "Concurrent callers share a fresh cached result",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "readerScopeAccepted",
        kind: AdapterKind::Direct {
            call: reader_scope_accepted,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "readerAuthStatus",
        kind: AdapterKind::Direct {
            call: reader_auth_status,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "authorizationMatchesMethod",
        kind: AdapterKind::Direct {
            call: authorization_matches_method,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "chunkCanContinue",
        kind: AdapterKind::Direct {
            call: chunk_can_continue,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "parseCommand",
        kind: AdapterKind::Direct {
            call: parse_command,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "enforceReader",
        kind: AdapterKind::Direct {
            call: enforce_reader,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "credentialSource",
        kind: AdapterKind::Direct {
            call: credential_source,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "scrubReason",
        kind: AdapterKind::KnownDivergence {
            call: scrub_reason,
            relation: scrub_reason_relation,
            applies: |_| true,
            finding: "P9-DIV-YT-REASON-REDACTION: Rust fails closed for a bare redaction marker or when the model output retains a case-insensitive secret",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "parseTimeout",
        kind: AdapterKind::Direct {
            call: parse_timeout,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "validVideoIds",
        kind: AdapterKind::KnownDivergence {
            call: valid_video_ids,
            relation: video_id_charset_relation,
            applies: video_id_charset_diverges,
            finding: "P9-DIV-YT-VIDEO-ID-CHARSET: production requires exactly 11 ASCII video ID characters",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "collectEnvAllowed",
        kind: AdapterKind::Direct {
            call: collect_env_allowed,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "collectPayloadAllowed",
        kind: AdapterKind::Direct {
            call: collect_payload_allowed,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "checkRequestLimit",
        kind: AdapterKind::Direct {
            call: check_request_limit,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "permitsWrite",
        kind: AdapterKind::Direct {
            call: permits_write,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "authorizationAllowed",
        kind: AdapterKind::Direct {
            call: authorization_allowed,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "refreshNeeded",
        kind: AdapterKind::Direct {
            call: refresh_needed,
        },
    },
];
fn field<'a>(a: &'a Value, key: &str) -> Result<&'a Value, AdapterError> {
    a.get(key).ok_or_else(|| AdapterError::Decode(key.into()))
}
fn string<'a>(a: &'a Value, key: &str) -> Result<&'a str, AdapterError> {
    field(a, key)?
        .as_str()
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn nat(a: &Value, key: &str) -> Result<usize, AdapterError> {
    let n =
        crate::canon::decode_u64(field(a, key)?).map_err(|_| AdapterError::Decode(key.into()))?;
    usize::try_from(n).map_err(|_| AdapterError::Domain(key.into()))
}
fn boolean(a: &Value, key: &str) -> Result<bool, AdapterError> {
    field(a, key)?
        .as_bool()
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn collect_admission(a: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_youtube_read::{ReadError, collect::collect};
    let videos = nat(a, "videos")?;
    let requests = nat(a, "requests")?;
    let size = nat(a, "size")?;
    if videos > 501 || size > 8 * 1024 * 1024 + 1 {
        return Err(AdapterError::Domain(
            "synthetic collect fixture bounds".into(),
        ));
    }
    let mut payload = serde_json::to_vec(&json!({"options": {
        "videos": vec!["/"; videos], "maxRequests": requests
    }}))
    .map_err(|e| AdapterError::Rust(e.to_string()))?;
    if size < payload.len() {
        return Err(AdapterError::Domain("size smaller than fixture".into()));
    }
    payload.resize(size, b' ');
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let result = runtime.block_on(collect(
        &noko_plugin_youtube_core::YouTubeTransport::default(),
        "synthetic",
        &payload,
        &tokio_util::sync::CancellationToken::new(),
    ));
    let outcome = match result {
        Ok(_) => "accepted",
        Err(ReadError::LimitExceeded) => "limit",
        Err(ReadError::InvalidRequest) => "invalid",
        Err(error) => return Err(AdapterError::Rust(error.to_string())),
    };
    Ok(json!(outcome))
}
fn parse_read_args(a: &Value) -> Result<Value, AdapterError> {
    let args: Vec<String> = serde_json::from_value(field(a, "args")?.clone())
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(json!(
        noko_plugin_youtube_read::parse_read_args(&args)
            .ok()
            .map(|(resource, _query)| resource.path())
    ))
}

fn refresh_count_relation(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}

fn concurrent_refresh_count(a: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_youtube_core::refresh::{CachedToken, TokenCache};
    use std::sync::atomic::{AtomicUsize, Ordering};
    let now = crate::canon::decode_u64(field(a, "now")?)
        .map_err(|_| AdapterError::Decode("now".into()))?;
    let expiry = crate::canon::decode_u64(field(a, "expiry")?)
        .map_err(|_| AdapterError::Decode("expiry".into()))?;
    let fail = boolean(a, "fail")?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let count = runtime.block_on(async {
        let cache = TokenCache::default();
        let calls = AtomicUsize::new(0);
        let refresh = || async {
            calls.fetch_add(1, Ordering::SeqCst);
            tokio::task::yield_now().await;
            if fail {
                return Err(());
            }
            Ok::<_, ()>(CachedToken {
                access_token: noko_google_auth::SecretString::new("synthetic"),
                expires_at: expiry,
            })
        };
        let (first, second, third, fourth) = tokio::join!(
            cache.get_or_refresh(now, refresh),
            cache.get_or_refresh(now, refresh),
            cache.get_or_refresh(now, refresh),
            cache.get_or_refresh(now, refresh)
        );
        if [first, second, third, fourth]
            .iter()
            .any(|result| result.is_err() != fail)
        {
            return Err(AdapterError::Rust("unexpected refresh outcome".into()));
        }
        Ok(calls.load(Ordering::SeqCst))
    })?;
    Ok(json!(count.to_string()))
}
fn valid_video_ids(a: &Value) -> Result<Value, AdapterError> {
    let ids: Vec<String> = serde_json::from_value(field(a, "ids")?.clone())
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(json!(noko_plugin_youtube_read::valid_video_ids(&ids)))
}
fn collect_env_allowed(a: &Value) -> Result<Value, AdapterError> {
    Ok(json!(noko_plugin_youtube_read::collect_env_allowed(
        string(a, "key")?
    )))
}
fn collect_payload_allowed(a: &Value) -> Result<Value, AdapterError> {
    Ok(json!(noko_plugin_youtube_read::collect_payload_allowed(
        nat(a, "size")?
    )))
}
fn check_request_limit(a: &Value) -> Result<Value, AdapterError> {
    let mut requests = nat(a, "requests")?;
    let result =
        noko_plugin_youtube_read::formal_hooks::check_request_limit(&mut requests, nat(a, "max")?);
    Ok(json!(result.ok().map(|()| requests.to_string())))
}
fn permits_write(a: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_youtube_core::YouTubeScope;
    let scope = if boolean(a, "forceSsl")? {
        YouTubeScope::ForceSsl
    } else {
        YouTubeScope::Readonly
    };
    Ok(json!(scope.permits_write()))
}
fn authorization_allowed(a: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_youtube_core::{YouTubeScope, oauth::authorization};
    let redirect = format!(
        "{}://{}{}:1234/callback",
        string(a, "scheme")?,
        if boolean(a, "hasUserinfo")? {
            "user@"
        } else {
            ""
        },
        string(a, "host")?
    );
    Ok(json!(
        authorization(string(a, "clientId")?, &redirect, YouTubeScope::Readonly).is_ok()
    ))
}

fn authorization_matches_method(a: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_youtube_core::{YouTubeScope, oauth::authorization};
    let redirect = format!(
        "{}://{}{}:1234/callback",
        string(a, "scheme")?,
        if boolean(a, "hasUserinfo")? {
            "user@"
        } else {
            ""
        },
        string(a, "host")?
    );
    let method = string(a, "method")?;
    let matches = authorization(string(a, "clientId")?, &redirect, YouTubeScope::Readonly)
        .is_ok_and(|authorization| {
            authorization
                .url
                .query_pairs()
                .any(|(key, value)| key == "code_challenge_method" && value == method)
        });
    Ok(json!(matches))
}

fn parse_command(a: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_youtube_cli::Command;
    let args: Vec<String> = serde_json::from_value(field(a, "args")?.clone())
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let command = noko_plugin_youtube_cli::parse_command(&args)
        .ok()
        .map(|c| match c {
            Command::Read => "read",
            Command::Collect => "collect",
            Command::Write => "write",
            Command::Auth => "auth",
            Command::Help => "help",
            Command::Version => "version",
        });
    Ok(json!(command))
}
fn enforce_reader(a: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_youtube_cli::Command;
    let command = match string(a, "command")? {
        "read" => Command::Read,
        "collect" => Command::Collect,
        "write" => Command::Write,
        "auth" => Command::Auth,
        "help" => Command::Help,
        "version" => Command::Version,
        _ => return Err(AdapterError::Decode("command".into())),
    };
    Ok(json!(
        noko_plugin_youtube_cli::enforce_reader(command).is_ok()
    ))
}
fn credential_source(a: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_youtube_core::CredentialSource;
    let source = noko_plugin_youtube_core::credential_source(
        boolean(a, "access")?,
        boolean(a, "json")?,
        boolean(a, "file")?,
    )
    .map(|s| match s {
        CredentialSource::AccessToken => "access",
        CredentialSource::TokenStoreJson => "json",
        CredentialSource::SavedFile => "file",
    });
    Ok(json!(source))
}
fn scrub_reason(a: &Value) -> Result<Value, AdapterError> {
    let secrets: Vec<String> = serde_json::from_value(field(a, "secrets")?.clone())
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let refs: Vec<&str> = secrets.iter().map(String::as_str).collect();
    match noko_plugin_youtube_core::scrub_reason(string(a, "reason")?, &refs) {
        Ok(result) => Ok(json!(result)),
        Err(_error)
            if modeled_scrub(a).is_some_and(|modeled| {
                only_markers(&modeled)
                    || refs.iter().any(|secret| {
                        !secret.is_empty()
                            && modeled.to_lowercase().contains(&secret.to_lowercase())
                    })
            }) =>
        {
            Ok(json!({"redactionFailed": true}))
        }
        Err(error) => Err(AdapterError::Rust(error.to_string())),
    }
}

fn collapse_markers(text: &str) -> String {
    let mut out = text.to_owned();
    while out.contains("[REDACTED][REDACTED]") {
        out = out.replace("[REDACTED][REDACTED]", "[REDACTED]");
    }
    out
}

/// A response that is nothing but redaction markers: Rust fails closed instead of returning it.
fn only_markers(text: &str) -> bool {
    !text.is_empty() && text.replace("[REDACTED]", "").is_empty()
}

fn modeled_scrub(args: &Value) -> Option<String> {
    let mut modeled = args["reason"].as_str()?.to_owned();
    for secret in args["secrets"].as_array()? {
        let secret = secret.as_str()?;
        if !secret.is_empty() {
            modeled = modeled.replace(secret, "[REDACTED]");
        }
    }
    Some(modeled)
}
fn scrub_reason_relation(args: &Value, actual: &Value, expected: &Value) -> bool {
    if actual == expected {
        return true;
    }
    let Some(expected) = expected.as_str() else {
        return false;
    };
    // Rust collapses adjacent or overlapping matches into one marker.
    if actual.as_str() == Some(collapse_markers(expected).as_str())
        && modeled_scrub(args).as_deref() == Some(expected)
    {
        return true;
    }
    modeled_scrub(args).as_deref() == Some(expected)
        && actual == &json!({"redactionFailed": true})
        && (only_markers(expected)
            || args["secrets"].as_array().is_some_and(|secrets| {
                secrets.iter().filter_map(Value::as_str).any(|secret| {
                    !secret.is_empty() && expected.to_lowercase().contains(&secret.to_lowercase())
                })
            }))
}

fn parse_timeout(a: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_youtube_core::parse_timeout(string(a, "input")?).is_ok()
    ))
}

fn refresh_needed(a: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_youtube_core::refresh::{CachedToken, TokenCache};
    use std::cell::Cell;
    let now = crate::canon::decode_u64(field(a, "now")?)
        .map_err(|_| AdapterError::Decode("now".into()))?;
    let expires_at = if field(a, "expiresAt")?.is_null() {
        None
    } else {
        Some(
            crate::canon::decode_u64(field(a, "expiresAt")?)
                .map_err(|_| AdapterError::Decode("expiresAt".into()))?,
        )
    };
    let runtime = tokio::runtime::Builder::new_current_thread()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let refreshed = runtime.block_on(async {
        let cache = TokenCache::default();
        if let Some(expires_at) = expires_at {
            let _: Result<_, ()> = cache
                .get_or_refresh(0, || async {
                    Ok(CachedToken {
                        access_token: noko_google_auth::SecretString::new("cached"),
                        expires_at,
                    })
                })
                .await;
        }
        let called = Cell::new(false);
        let _: Result<_, ()> = cache
            .get_or_refresh(now, || async {
                called.set(true);
                Ok(CachedToken {
                    access_token: noko_google_auth::SecretString::new("refreshed"),
                    expires_at: u64::MAX,
                })
            })
            .await;
        called.get()
    });
    Ok(json!(refreshed))
}

fn chunk_can_continue(a: &Value) -> Result<Value, AdapterError> {
    let status =
        u16::try_from(nat(a, "status")?).map_err(|_| AdapterError::Domain("status".into()))?;
    let range = match &a["range"] {
        Value::Null => None,
        Value::String(value) => Some(value.as_str()),
        _ => return Err(AdapterError::Decode("range".into())),
    };
    Ok(json!(
        noko_plugin_youtube_write::formal_hooks::chunk_can_continue(
            status,
            range,
            string(a, "expectedRange")?
        )
    ))
}

fn video_id_charset_diverges(a: &Value) -> bool {
    let Some(ids) = a.get("ids").and_then(Value::as_array) else {
        return false;
    };
    (1..=50).contains(&ids.len())
        && ids
            .iter()
            .all(|id| id.as_str().is_some_and(|id| !id.is_empty()))
        && ids
            .iter()
            .any(|id| id.as_str().is_some_and(|id| id.len() != 11))
}

fn video_id_charset_relation(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected || (actual == &json!(false) && expected == &json!(true))
}

struct NoBrowser;
impl noko_oauth::BrowserOpener for NoBrowser {
    fn present<'a>(
        &'a self,
        _: &'a str,
        _: &'a noko_tool_kit::EnvMap,
        _: bool,
        _: &'a mut dyn noko_tool_kit::ProgressWriter,
        _: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<dyn std::future::Future<Output = Result<(), noko_oauth::OAuthError>> + Send + 'a>,
    > {
        Box::pin(async { Err(noko_oauth::OAuthError::BrowserUnavailable) })
    }
}
struct NoTransport;
impl noko_oauth::HttpTransport for NoTransport {
    fn post_form<'a>(
        &'a self,
        _: noko_oauth::TokenRequest,
        _: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<noko_oauth::TokenResponse, noko_oauth::OAuthError>,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async { Err(noko_oauth::OAuthError::BrowserUnavailable) })
    }
}
struct SilentProgress;
impl noko_tool_kit::ProgressWriter for SilentProgress {
    fn write_progress(&self, _: &str) {}
}

fn reader_auth_status(a: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_youtube_core::{
        YouTubeScope,
        auth::{AuthOptions, dispatch},
        store::TokenStore,
    };
    let dir = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let root = std::fs::canonicalize(dir.path()).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let store = TokenStore::new(root.join("auth"));
    let mut token = json!({"access_token": if boolean(a, "access")? { "synthetic" } else { "" }});
    if boolean(a, "scopePresent")? {
        token["scope"] = json!(if boolean(a, "onlyReadonly")? {
            "https://www.googleapis.com/auth/youtube.readonly"
        } else {
            "https://www.googleapis.com/auth/youtube.force-ssl"
        });
    }
    store
        .write(&serde_json::to_vec(&token).map_err(|e| AdapterError::Rust(e.to_string()))?)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let env = noko_tool_kit::EnvMap::new();
    let mut progress = SilentProgress;
    let options = AuthOptions {
        store: &store,
        readonly_only: true,
        client_id: "synthetic",
        client_secret: "",
        browser: &NoBrowser,
        transport: &NoTransport,
        clock: &noko_clock::SystemClock,
        env: &env,
        progress: &mut progress,
        scope: YouTubeScope::Readonly,
        no_open: true,
        timeout: std::time::Duration::from_secs(1),
    };
    let runtime = tokio::runtime::Builder::new_current_thread()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(
        runtime
            .block_on(dispatch(
                "status",
                options,
                tokio_util::sync::CancellationToken::new()
            ))
            .is_ok()
    ))
}

fn reader_scope_accepted(a: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_youtube_core::{auth::ensure_readonly, store::TokenStore};
    let dir = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let root = std::fs::canonicalize(dir.path()).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let store = TokenStore::new(root.join("auth"));
    let mut token = json!({"access_token":"synthetic"});
    if boolean(a, "scopePresent")? {
        token["scope"] = json!(if boolean(a, "onlyReadonly")? {
            "https://www.googleapis.com/auth/youtube.readonly"
        } else {
            "https://www.googleapis.com/auth/youtube.force-ssl"
        });
    }
    store
        .write(&serde_json::to_vec(&token).map_err(|e| AdapterError::Rust(e.to_string()))?)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(ensure_readonly(&store).is_ok()))
}
