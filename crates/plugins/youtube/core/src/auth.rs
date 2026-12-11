//! Authentication commands over the private token store.
use crate::{
    oauth,
    refresh::{CachedToken, TokenCache},
    store::TokenStore,
};
use noko_oauth::{BrowserOpener, HttpTransport, SecretString};
use noko_tool_kit::{EnvMap, ProgressWriter};
use serde::{Deserialize, Serialize};
use tokio_util::sync::CancellationToken;

#[derive(Deserialize, Serialize)]
struct Tokens {
    access_token: String,
    #[serde(default)]
    refresh_token: String,
    #[serde(default)]
    expires_at: Option<serde_json::Value>,
    #[serde(default)]
    scope: Option<String>,
}

/// Injected authentication dependencies and settings.
pub struct AuthOptions<'a> {
    pub store: &'a TokenStore,
    pub readonly_only: bool,
    pub client_id: &'a str,
    pub client_secret: &'a str,
    pub browser: &'a dyn BrowserOpener,
    pub transport: &'a dyn HttpTransport,
    pub clock: &'a dyn noko_clock::Clock,
    pub env: &'a EnvMap,
    pub progress: &'a mut dyn ProgressWriter,
    pub scope: crate::YouTubeScope,
    pub no_open: bool,
    pub timeout: std::time::Duration,
}

fn load(store: &TokenStore) -> Result<Tokens, &'static str> {
    let bytes = store
        .read()
        .map_err(|_| "unable to read saved credentials")?;
    serde_json::from_slice(&bytes).map_err(|_| "invalid saved credentials")
}

fn save(
    store: &TokenStore,
    response: noko_oauth::TokenResponse,
    old_refresh: &str,
    old_scope: Option<&str>,
    readonly_only: bool,
) -> Result<(), &'static str> {
    if !(200..300).contains(&response.status) {
        return Err("authentication provider rejected request");
    }
    let value: serde_json::Value =
        serde_json::from_slice(&response.body).map_err(|_| "invalid authentication response")?;
    let access = value
        .get("access_token")
        .and_then(|v| v.as_str())
        .filter(|v| !v.is_empty())
        .ok_or("invalid authentication response")?;
    let refresh = value
        .get("refresh_token")
        .and_then(|v| v.as_str())
        .filter(|v| !v.is_empty())
        .unwrap_or(old_refresh);
    let expires_at = value
        .get("expires_in")
        .and_then(|v| v.as_i64())
        .and_then(|v| chrono::Utc::now().checked_add_signed(chrono::Duration::try_seconds(v)?))
        .map(crate::format_timestamp)
        .map(serde_json::Value::String);
    let tokens = Tokens {
        access_token: access.into(),
        refresh_token: refresh.into(),
        expires_at,
        scope: value
            .get("scope")
            .and_then(|v| v.as_str())
            .map(str::to_owned)
            .or_else(|| old_scope.map(str::to_owned)),
    };
    if readonly_only && !readonly_scope(tokens.scope.as_deref()) {
        return Err("saved credentials exceed readonly scope");
    }
    let bytes = serde_json::to_vec(&tokens).map_err(|_| "unable to serialize credentials")?;
    store
        .write(&bytes)
        .map_err(|_| "unable to save credentials")
}

/// Execute one authentication subcommand without reading process environment.
pub async fn dispatch(
    command: &str,
    options: AuthOptions<'_>,
    cancel: CancellationToken,
) -> Result<&'static str, &'static str> {
    match command {
        "status" => {
            let tokens = load(options.store)?;
            if options.readonly_only {
                ensure_readonly(options.store)?;
            }
            if tokens.access_token.is_empty() {
                return Err("invalid saved credentials");
            }
            Ok("authenticated")
        }
        "logout" => {
            options
                .store
                .remove()
                .map_err(|_| "unable to remove saved credentials")?;
            Ok("logged out")
        }
        "login" => {
            let response = oauth::login(
                oauth::Login {
                    client_id: options.client_id,
                    client_secret: options.client_secret,
                    scope: options.scope,
                    browser: options.browser,
                    transport: options.transport,
                    clock: options.clock,
                    env: options.env,
                    progress: options.progress,
                    no_open: options.no_open,
                    timeout: options.timeout,
                },
                cancel,
            )
            .await
            .map_err(|_| "authentication failed")?;
            save(
                options.store,
                response,
                "",
                Some(match options.scope {
                    crate::YouTubeScope::Readonly => {
                        "https://www.googleapis.com/auth/youtube.readonly"
                    }
                    crate::YouTubeScope::ForceSsl => {
                        "https://www.googleapis.com/auth/youtube.force-ssl"
                    }
                }),
                options.readonly_only,
            )?;
            Ok("authenticated")
        }
        "refresh" => {
            let tokens = load(options.store)?;
            let response = oauth::refresh(
                options.transport,
                options.client_id,
                options.client_secret,
                &tokens.refresh_token,
                cancel,
            )
            .await
            .map_err(|_| "authentication refresh failed")?;
            save(
                options.store,
                response,
                &tokens.refresh_token,
                tokens.scope.as_deref(),
                options.readonly_only,
            )?;
            Ok("credentials refreshed")
        }
        _ => Err("unknown authentication command"),
    }
}

/// Resolve credentials in explicit-token, supplied JSON, saved-file order.
pub fn access_token(
    store: &TokenStore,
    direct: Option<&str>,
    json: Option<&str>,
) -> Result<String, &'static str> {
    if direct.is_some_and(|value| !value.is_empty()) || json.is_some_and(|value| !value.is_empty())
    {
        return supplied_access_token(direct, json);
    }
    let tokens = load(store)?;
    if tokens.access_token.is_empty() {
        return Err("access token is required");
    }
    Ok(tokens.access_token)
}

/// Resolve only explicitly supplied credentials without accessing a store or refreshing.
pub fn supplied_access_token(
    direct: Option<&str>,
    json: Option<&str>,
) -> Result<String, &'static str> {
    if let Some(token) = direct.filter(|value| !value.is_empty()) {
        return Ok(token.to_owned());
    }
    let json = json
        .filter(|value| !value.is_empty())
        .ok_or("access token is required")?;
    let tokens: Tokens = serde_json::from_str(json).map_err(|_| "invalid supplied credentials")?;
    if tokens.access_token.is_empty() {
        return Err("access token is required");
    }
    Ok(tokens.access_token)
}

/// Dependencies for resolving and refreshing a saved credential.
pub struct TokenResolver<'a> {
    pub cache: &'a TokenCache,
    pub store: &'a TokenStore,
    pub readonly_only: bool,
    pub transport: &'a dyn HttpTransport,
    pub client_id: &'a str,
    pub client_secret: &'a str,
}

/// Resolve a token, refreshing expiring saved credentials under a shared single-flight lock.
pub async fn access_token_with_refresh(
    resolver: TokenResolver<'_>,
    direct: Option<&str>,
    json: Option<&str>,
    cancel: CancellationToken,
) -> Result<String, &'static str> {
    if direct.is_some_and(|v| !v.is_empty()) || json.is_some_and(|v| !v.is_empty()) {
        return access_token(resolver.store, direct, json);
    }
    let now = chrono::Utc::now().timestamp().max(0) as u64;
    let value = resolver
        .cache
        .get_or_refresh(now, || async {
            let mut tokens = load(resolver.store)?;
            let expiry = match tokens.expires_at.as_ref() {
                Some(serde_json::Value::String(value)) => {
                    chrono::DateTime::parse_from_rfc3339(value)
                        .ok()
                        .map(|v| v.timestamp())
                }
                Some(serde_json::Value::Number(value)) => value
                    .as_f64()
                    .and_then(crate::legacy_reference_date)
                    .map(|v| v.timestamp()),
                _ => None,
            }
            .and_then(|v| u64::try_from(v).ok())
            .unwrap_or(u64::MAX);
            if expiry <= now.saturating_add(60) {
                let response = oauth::refresh(
                    resolver.transport,
                    resolver.client_id,
                    resolver.client_secret,
                    &tokens.refresh_token,
                    cancel,
                )
                .await
                .map_err(|_| "authentication refresh failed")?;
                save(
                    resolver.store,
                    response,
                    &tokens.refresh_token,
                    tokens.scope.as_deref(),
                    resolver.readonly_only,
                )?;
                tokens = load(resolver.store)?;
                let expiry = tokens
                    .expires_at
                    .as_ref()
                    .and_then(|v| v.as_str())
                    .and_then(|v| chrono::DateTime::parse_from_rfc3339(v).ok())
                    .and_then(|v| u64::try_from(v.timestamp()).ok())
                    .unwrap_or(u64::MAX);
                if tokens.access_token.is_empty() {
                    return Err("access token is required");
                }
                return Ok(CachedToken {
                    access_token: SecretString::new(tokens.access_token),
                    expires_at: expiry,
                });
            }
            if tokens.access_token.is_empty() {
                return Err("access token is required");
            }
            Ok(CachedToken {
                access_token: SecretString::new(tokens.access_token),
                expires_at: expiry,
            })
        })
        .await?;
    Ok(value.expose_secret().to_owned())
}

/// Refuse saved credentials whose granted scopes are unknown or exceed read-only access.
pub fn ensure_readonly(store: &TokenStore) -> Result<(), &'static str> {
    let bytes = store
        .read()
        .map_err(|_| "unable to read saved credentials")?;
    let value: serde_json::Value =
        serde_json::from_slice(&bytes).map_err(|_| "invalid saved credentials")?;
    ensure_readonly_value(&value, true)?;
    Ok(())
}

fn readonly_scope(scope: Option<&str>) -> bool {
    scope.is_some_and(|scope| {
        let mut scopes = scope.split_whitespace().peekable();
        scopes.peek().is_some()
            && scopes.all(|s| s == "https://www.googleapis.com/auth/youtube.readonly")
    })
}

/// Reject explicitly supplied credential scopes that exceed reader access.
pub fn ensure_supplied_readonly(json: Option<&str>) -> Result<(), &'static str> {
    if let Some(json) = json.filter(|s| !s.is_empty()) {
        let value: serde_json::Value =
            serde_json::from_str(json).map_err(|_| "invalid supplied credentials")?;
        ensure_readonly_value(&value, true)?;
    }
    Ok(())
}

fn ensure_readonly_value(
    value: &serde_json::Value,
    require_scope: bool,
) -> Result<(), &'static str> {
    let mut found = false;
    for key in ["scope", "scopes"] {
        if let Some(scopes) = value.get(key) {
            found = true;
            let valid = match scopes {
                serde_json::Value::String(scope) => readonly_scope(Some(scope)),
                serde_json::Value::Array(scopes) => {
                    !scopes.is_empty()
                        && scopes
                            .iter()
                            .all(|scope| scope.as_str().is_some_and(|s| readonly_scope(Some(s))))
                }
                _ => false,
            };
            if !valid {
                return Err("saved credentials exceed readonly scope");
            }
        }
    }
    if require_scope && !found {
        return Err("saved credential scopes are unknown");
    }
    Ok(())
}
