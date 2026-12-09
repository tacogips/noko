//! Environment isolation and credential source selection.
use noko_tool_kit::EnvMap;
use std::path::{Path, PathBuf};

/// A configuration value or path is invalid or ambiguous.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum EnvError {
    #[error("Invalid profile name")]
    InvalidProfile,
    #[error("Conflicting authentication configuration")]
    Conflict,
    #[error("An absolute configuration path is required")]
    InvalidPath,
}

/// An identifier safe for use as a single path component and as an environment variable infix.
///
/// Only lowercase ASCII letters, digits and `-` are accepted, so distinct names never share a
/// variable and never share a directory on a case-insensitive filesystem.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ProfileName(String);
impl ProfileName {
    /// Validate a profile identifier.
    ///
    /// # Errors
    /// [`EnvError::InvalidProfile`] for an empty name, more than 128 bytes, or any other
    /// character, including `_` and uppercase letters.
    pub fn parse(value: &str) -> Result<Self, EnvError> {
        if value.is_empty()
            || value.len() > 128
            || !value
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        {
            return Err(EnvError::InvalidProfile);
        }
        Ok(Self(value.to_owned()))
    }
    /// Return the validated value.
    pub fn as_str(&self) -> &str {
        &self.0
    }
    /// The part of a variable name that binds a value to this profile.
    pub(crate) fn env_infix(&self) -> String {
        format!(
            "CREDENTIAL_{}_",
            self.0.to_ascii_uppercase().replace('-', "_")
        )
    }
}

/// The winning credential source.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TokenSource {
    Explicit,
    Stored,
    None,
}

/// Select a source; explicit presence includes an empty value.
pub fn select_token_source(explicit: bool, stored: bool) -> TokenSource {
    if explicit {
        TokenSource::Explicit
    } else if stored {
        TokenSource::Stored
    } else {
        TokenSource::None
    }
}

/// A token becomes due at or before its proactive refresh margin.
pub fn refresh_due(now: u64, expires_at: u64, margin: u64) -> bool {
    expires_at <= now.saturating_add(margin)
}

/// Possible external credential bindings.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExternalSource {
    AccessToken,
    TokenStoreJson,
    TokenStorePath,
    ServiceAccountJson,
    ServiceAccountPath,
}

/// Presence flags for one profile or product's external credential bindings.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct EnvGroup {
    pub access_token: bool,
    pub token_store_json: bool,
    pub token_store_path: bool,
    pub service_account_json: bool,
    pub service_account_path: bool,
}
impl EnvGroup {
    fn select(self) -> Result<Option<ExternalSource>, EnvError> {
        let sources = [
            (self.access_token, ExternalSource::AccessToken),
            (self.token_store_json, ExternalSource::TokenStoreJson),
            (self.token_store_path, ExternalSource::TokenStorePath),
            (
                self.service_account_json,
                ExternalSource::ServiceAccountJson,
            ),
            (
                self.service_account_path,
                ExternalSource::ServiceAccountPath,
            ),
        ];
        let mut active = sources
            .into_iter()
            .filter_map(|(present, source)| present.then_some(source));
        let selected = active.next();
        if active.next().is_some() {
            return Err(EnvError::Conflict);
        }
        Ok(selected)
    }
    fn any(self) -> bool {
        self.access_token
            || self.token_store_json
            || self.token_store_path
            || self.service_account_json
            || self.service_account_path
    }
}

/// Profile bindings shadow product bindings, including conflicting product bindings.
pub fn select_external(
    profile: EnvGroup,
    product: EnvGroup,
) -> Result<Option<ExternalSource>, EnvError> {
    if profile.any() {
        profile.select()
    } else {
        product.select()
    }
}

/// Resolve an XDG root against an explicitly supplied home directory.
pub fn xdg_root(env: &EnvMap, variable: &str, fallback: &str) -> Result<PathBuf, EnvError> {
    let value = match env.get(variable).filter(|value| !value.is_empty()) {
        Some(value) => PathBuf::from(value),
        None => {
            let home = env
                .get("HOME")
                .filter(|value| !value.is_empty())
                .ok_or(EnvError::InvalidPath)?;
            let path = Path::new(home);
            if !path.is_absolute() {
                return Err(EnvError::InvalidPath);
            }
            path.join(fallback)
        }
    };
    if !value.is_absolute() {
        return Err(EnvError::InvalidPath);
    }
    Ok(value)
}

/// Select a callback configuration without sharing it across distinct OAuth clients.
pub fn callback_config<'a>(
    product_callback: Option<&'a Path>,
    service_callback: Option<&'a Path>,
    product_has_client: bool,
) -> Option<&'a Path> {
    product_callback.or({
        if product_has_client {
            None
        } else {
            service_callback
        }
    })
}

use crate::product::GoogleProduct;

/// Product environment prefix.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ProductNames {
    pub canonical_prefix: &'static str,
}

/// Return the environment names for a product.
pub fn product_names(product: GoogleProduct) -> ProductNames {
    let canonical_prefix = match product {
        GoogleProduct::Calendar => "NOKO_GOOGLE_CALENDAR_",
        GoogleProduct::Gmail => "NOKO_GMAIL_",
        GoogleProduct::Docs => "NOKO_GOOGLE_DOCS_",
        GoogleProduct::Sheets => "NOKO_GOOGLE_SHEETS_",
        GoogleProduct::Drive => "NOKO_GOOGLE_DRIVE_",
        GoogleProduct::Analytics => "NOKO_GOOGLE_ANALYTICS_",
        GoogleProduct::Marketing => "NOKO_GOOGLE_MARKETING_",
        GoogleProduct::Ocr => "NOKO_GOOGLE_DOCUMENT_OCR_",
        GoogleProduct::Service => "NOKO_GOOGLE_SERVICE_",
        GoogleProduct::Youtube => "NOKO_YOUTUBE_",
    };
    ProductNames { canonical_prefix }
}

fn resolve_product_value<'a>(
    env: &'a EnvMap,
    product: GoogleProduct,
    profile: Option<&ProfileName>,
    suffix: &str,
) -> Option<&'a str> {
    let prefix = product_names(product).canonical_prefix;
    let component = profile.map(ProfileName::env_infix).unwrap_or_default();
    env.get(&format!("{prefix}{component}{suffix}"))
        .map(String::as_str)
}

fn group_for(env: &EnvMap, product: GoogleProduct, profile: Option<&ProfileName>) -> EnvGroup {
    let present = |suffix| resolve_product_value(env, product, profile, suffix).is_some();
    EnvGroup {
        access_token: present("ACCESS_TOKEN"),
        token_store_json: present("TOKEN_STORE_JSON"),
        token_store_path: present("TOKEN_STORE_PATH"),
        service_account_json: present("SERVICE_ACCOUNT_JSON"),
        service_account_path: present("SERVICE_ACCOUNT_PATH"),
    }
}

/// Resolve a product's explicit credential, retaining empty-value presence.
pub fn external_source(
    env: &EnvMap,
    product: GoogleProduct,
    profile: Option<&ProfileName>,
) -> Result<Option<ExternalSource>, EnvError> {
    if let Some(profile) = profile {
        let group = group_for(env, product, Some(profile));
        if group.any() {
            return group.select();
        }
    }
    group_for(env, product, None).select()
}

/// An explicitly configured OAuth client source.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClientSource<'a> {
    Json(&'a str),
    Path(&'a str),
}

/// Resolve the profile client first; reject two sources at the selected scope.
pub fn oauth_client_source<'a>(
    env: &'a EnvMap,
    product: GoogleProduct,
    profile: Option<&ProfileName>,
) -> Result<Option<ClientSource<'a>>, EnvError> {
    fn at<'a>(
        env: &'a EnvMap,
        product: GoogleProduct,
        profile: Option<&ProfileName>,
    ) -> Result<Option<ClientSource<'a>>, EnvError> {
        match (
            resolve_product_value(env, product, profile, "OAUTH_CLIENT_JSON"),
            resolve_product_value(env, product, profile, "OAUTH_CLIENT_PATH"),
        ) {
            (Some(_), Some(_)) => Err(EnvError::Conflict),
            (Some(value), None) => Ok(Some(ClientSource::Json(value))),
            (None, Some(value)) => Ok(Some(ClientSource::Path(value))),
            (None, None) => Ok(None),
        }
    }
    if let Some(profile) = profile
        && let Some(source) = at(env, product, Some(profile))?
    {
        return Ok(Some(source));
    }
    at(env, product, None)
}

/// Select configuration files given previously verified candidates.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ConfigPaths<'a> {
    pub client: Option<&'a Path>,
    pub callback: Option<&'a Path>,
}

/// Product client precedes the shared client; callbacks cannot cross client boundaries.
pub fn select_config_paths<'a>(
    product_client: Option<&'a Path>,
    product_callback: Option<&'a Path>,
    service_client: Option<&'a Path>,
    service_callback: Option<&'a Path>,
    env_client_present: bool,
) -> ConfigPaths<'a> {
    ConfigPaths {
        client: if env_client_present {
            None
        } else {
            product_client.or(service_client)
        },
        callback: callback_config(
            product_callback,
            service_callback,
            env_client_present || product_client.is_some(),
        ),
    }
}

/// Return the configured executable override, retaining empty-value presence.
pub fn gcloud_executable_override(env: &EnvMap) -> Option<&str> {
    env.get("NOKO_GOOGLE_GCLOUD_PATH").map(String::as_str)
}

/// Resolve an explicitly configured access token, retaining empty-value presence.
/// Other explicit credential types must be handled by their respective providers.
pub fn explicit_access_token<'a>(
    env: &'a EnvMap,
    product: GoogleProduct,
    profile: Option<&ProfileName>,
) -> Result<Option<&'a str>, EnvError> {
    match external_source(env, product, profile)? {
        None => Ok(None),
        Some(ExternalSource::AccessToken) => {
            if let Some(profile) = profile
                && let Some(value) =
                    resolve_product_value(env, product, Some(profile), "ACCESS_TOKEN")
            {
                return Ok(Some(value));
            }
            Ok(resolve_product_value(env, product, None, "ACCESS_TOKEN"))
        }
        Some(_) => Err(EnvError::Conflict),
    }
}

/// Resolve the selected explicit credential and its value without consulting ambient state.
pub fn explicit_credential<'a>(
    env: &'a EnvMap,
    product: GoogleProduct,
    profile: Option<&ProfileName>,
) -> Result<Option<(ExternalSource, &'a str)>, EnvError> {
    let Some(source) = external_source(env, product, profile)? else {
        return Ok(None);
    };
    let suffix = match source {
        ExternalSource::AccessToken => "ACCESS_TOKEN",
        ExternalSource::TokenStoreJson => "TOKEN_STORE_JSON",
        ExternalSource::TokenStorePath => "TOKEN_STORE_PATH",
        ExternalSource::ServiceAccountJson => "SERVICE_ACCOUNT_JSON",
        ExternalSource::ServiceAccountPath => "SERVICE_ACCOUNT_PATH",
    };
    if let Some(profile) = profile
        && let Some(value) = resolve_product_value(env, product, Some(profile), suffix)
    {
        return Ok(Some((source, value)));
    }
    Ok(resolve_product_value(env, product, None, suffix).map(|value| (source, value)))
}
