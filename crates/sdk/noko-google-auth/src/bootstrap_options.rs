//! Invocation-level profile and marketing selection.
use super::{BootstrapError, GoogleProduct, ProfileName};
use crate::product::{GoogleRole, MarketingSubProduct, scopes_for};

pub(super) fn selected_profile(
    args: &[String],
    product: GoogleProduct,
    role: &str,
) -> Result<Option<ProfileName>, BootstrapError> {
    let mut profile = None;
    let mut sub = None;
    let mut index = 0;
    while index < args.len() {
        let (key, inline) = args[index]
            .split_once('=')
            .map_or((args[index].as_str(), None), |(key, value)| {
                (key, Some(value))
            });
        if matches!(
            key,
            "--profile" | "--credential" | "--oauth-profile" | "--product"
        ) {
            let value = match inline {
                Some(value) => value,
                None => {
                    index += 1;
                    args.get(index)
                        .map(String::as_str)
                        .filter(|v| !v.starts_with("--"))
                        .ok_or(BootstrapError)?
                }
            };
            if key == "--product" {
                if sub.replace(value).is_some() {
                    return Err(BootstrapError);
                }
            } else if profile
                .replace(ProfileName::parse(value).map_err(|_| BootstrapError)?)
                .is_some()
            {
                return Err(BootstrapError);
            }
        }
        index += 1;
    }
    let parsed_role = match role {
        "reader" => GoogleRole::Reader,
        "draft" => GoogleRole::Draft,
        "sender" => GoogleRole::Sender,
        "threads" => GoogleRole::Threads,
        "message-box" | "messagebox" => GoogleRole::MessageBox,
        "writer" => GoogleRole::Writer,
        "deleter" => GoogleRole::Deleter,
        "admin" => GoogleRole::Admin,
        "auth" => GoogleRole::Auth,
        _ => return Err(BootstrapError),
    };
    let parsed_sub = match sub {
        Some("google-ads") => Some(MarketingSubProduct::GoogleAds),
        Some("adsense") => Some(MarketingSubProduct::AdSense),
        Some("admob") => Some(MarketingSubProduct::AdMob),
        Some("analytics-data") => Some(MarketingSubProduct::AnalyticsData),
        Some("search-console") => Some(MarketingSubProduct::SearchConsole),
        None if product == GoogleProduct::Marketing => Some(MarketingSubProduct::GoogleAds),
        None => None,
        _ => return Err(BootstrapError),
    };
    if scopes_for(product, parsed_role, parsed_sub).is_none() {
        return Err(BootstrapError);
    }
    if profile.is_none()
        && product == GoogleProduct::Marketing
        && let Some(sub) = sub
    {
        profile = Some(ProfileName::parse(&format!("{sub}-{role}")).map_err(|_| BootstrapError)?);
    }
    Ok(profile)
}

/// Reject malformed or repeated profile flags without validating their values.
pub(super) fn check_profile_syntax(args: &[String]) -> Result<Option<ProfileName>, BootstrapError> {
    let mut found = false;
    let mut profile = None;
    let mut index = 0;
    while index < args.len() {
        let (key, inline) = args[index]
            .split_once('=')
            .map_or((args[index].as_str(), None), |(key, value)| {
                (key, Some(value))
            });
        if matches!(key, "--profile" | "--credential" | "--oauth-profile") {
            if found {
                return Err(BootstrapError);
            }
            found = true;
            let value = match inline {
                Some(value) => value,
                None => {
                    index += 1;
                    args.get(index)
                        .map(String::as_str)
                        .filter(|v| !v.starts_with("--"))
                        .ok_or(BootstrapError)?
                }
            };
            profile = ProfileName::parse(value).ok();
        }
        index += 1;
    }
    Ok(profile)
}
