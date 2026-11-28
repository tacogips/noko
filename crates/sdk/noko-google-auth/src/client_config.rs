//! Validation of Google OAuth client documents and redirect URIs.
use crate::{SecretString, error::ConfigError};
use serde_json::Value;
use url::{Host, Url};

const MAX_DOCUMENT: usize = 1_048_576;
const AUTH_URIS: [&str; 2] = [
    "https://accounts.google.com/o/oauth2/auth",
    "https://accounts.google.com/o/oauth2/v2/auth",
];
const TOKEN_URI: &str = "https://oauth2.googleapis.com/token";

/// A validated HTTPS or loopback HTTP redirect URI.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ValidatedRedirectUri {
    Https(Url),
    HttpLoopback(Url),
}

impl ValidatedRedirectUri {
    /// Parses a redirect, rejecting ambiguous or unsafe URI components.
    pub fn parse(input: &str) -> Result<Self, ConfigError> {
        if input.len() > 2048
            || input.contains('%')
            || !input.bytes().all(|b| (33..=126).contains(&b))
        {
            return Err(ConfigError);
        }
        let authority = input
            .split_once("://")
            .map(|(_, rest)| rest.split(['/', '?', '#']).next().unwrap_or(""));
        if authority.is_some_and(|value| value.contains('@')) {
            return Err(ConfigError);
        }
        let url = Url::parse(input).map_err(|_| ConfigError)?;
        if !url.username().is_empty()
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some()
            || url.port() == Some(0)
        {
            return Err(ConfigError);
        }
        match url.scheme() {
            "https" if url.host().is_some() => Ok(Self::Https(url)),
            "http"
                if matches!(url.host(), Some(Host::Ipv4(ip)) if ip.is_loopback())
                    || matches!(url.host(), Some(Host::Ipv6(ip)) if ip.is_loopback()) =>
            {
                Ok(Self::HttpLoopback(url))
            }
            _ => Err(ConfigError),
        }
    }
}

/// Fully validated registered Google OAuth client.
#[derive(Debug, Clone)]
pub enum OAuthClientConfig {
    Installed {
        client_id: String,
        auth_uri: Url,
        token_uri: Url,
        redirects: Vec<ValidatedRedirectUri>,
    },
    Web {
        client_id: String,
        client_secret: SecretString,
        auth_uri: Url,
        token_uri: Url,
        redirects: Vec<ValidatedRedirectUri>,
    },
}

/// Validated desktop client usable by gcloud.
#[derive(Debug, Clone)]
pub struct DesktopClient {
    pub client_id: String,
}

fn document(input: &[u8]) -> Result<Value, ConfigError> {
    if input.len() > MAX_DOCUMENT {
        return Err(ConfigError);
    }
    serde_json::from_slice(input).map_err(|_| ConfigError)
}
fn text<'a>(value: &'a Value, key: &str) -> Result<&'a str, ConfigError> {
    value
        .get(key)
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or(ConfigError)
}
fn check_auth(input: &str) -> Result<Url, ConfigError> {
    if !AUTH_URIS.contains(&input) {
        return Err(ConfigError);
    }
    Url::parse(input).map_err(|_| ConfigError)
}
fn check_token(input: &str) -> Result<Url, ConfigError> {
    if input != TOKEN_URI {
        return Err(ConfigError);
    }
    Url::parse(input).map_err(|_| ConfigError)
}

/// Validates a complete installed or web client document.
pub fn validate_full_client(input: &[u8]) -> Result<OAuthClientConfig, ConfigError> {
    let root = document(input)?;
    let obj = root.as_object().ok_or(ConfigError)?;
    let installed = obj.contains_key("installed");
    let web = obj.contains_key("web");
    if installed == web {
        return Err(ConfigError);
    }
    let client = obj
        .get(if installed { "installed" } else { "web" })
        .and_then(Value::as_object)
        .ok_or(ConfigError)?;
    let client = Value::Object(client.clone());
    let client_id = text(&client, "client_id")?.to_owned();
    let auth_uri = check_auth(text(&client, "auth_uri")?)?;
    let token_uri = check_token(text(&client, "token_uri")?)?;
    let redirects: Vec<_> = client
        .get("redirect_uris")
        .and_then(Value::as_array)
        .ok_or(ConfigError)?
        .iter()
        .map(|v| ValidatedRedirectUri::parse(v.as_str().ok_or(ConfigError)?))
        .collect::<Result<_, _>>()?;
    if redirects.is_empty() {
        return Err(ConfigError);
    }
    if installed {
        if !redirects
            .iter()
            .any(|r| matches!(r, ValidatedRedirectUri::HttpLoopback(_)))
        {
            return Err(ConfigError);
        }
        Ok(OAuthClientConfig::Installed {
            client_id,
            auth_uri,
            token_uri,
            redirects,
        })
    } else {
        let client_secret = SecretString::new(text(&client, "client_secret")?);
        Ok(OAuthClientConfig::Web {
            client_id,
            client_secret,
            auth_uri,
            token_uri,
            redirects,
        })
    }
}

/// Validates a full or minimal desktop client for gcloud.
pub fn validate_desktop_gcloud_client(input: &[u8]) -> Result<DesktopClient, ConfigError> {
    let root = document(input)?;
    let root = root.as_object().ok_or(ConfigError)?;
    if root.contains_key("web") {
        return Err(ConfigError);
    }
    let installed = root
        .get("installed")
        .filter(|v| v.is_object())
        .ok_or(ConfigError)?;
    let client_id = text(installed, "client_id")?.to_owned();
    if installed.get("auth_uri").is_some() {
        check_auth(text(installed, "auth_uri")?)?;
    }
    if installed.get("token_uri").is_some() {
        check_token(text(installed, "token_uri")?)?;
    }
    Ok(DesktopClient { client_id })
}
