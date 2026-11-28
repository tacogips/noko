//! Plan-only AdMob native ad unit creation.
use noko_plugin_gmarketing_core::{Action, PolicyError};
use serde_json::{Value, json};

/// Build a native ad unit plan. Validation and application are not supported.
pub fn native_ad_unit(
    action: Action,
    account: &str,
    app: &str,
    display_name: &str,
) -> Result<Value, PolicyError> {
    super::check_admob_action(action)?;
    if account.is_empty()
        || app.is_empty()
        || display_name.trim().is_empty()
        || account.contains('/')
        || app.contains('/')
    {
        return Err(PolicyError::InvalidResource);
    }
    Ok(
        json!({"account":format!("accounts/{account}"),"adUnit":{"appId":app,"displayName":display_name,"adFormat":"NATIVE"}}),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn plan_only() {
        assert!(native_ad_unit(Action::Plan, "pub-123", "app", "name").is_ok());
        assert!(native_ad_unit(Action::Validate, "pub-123", "app", "name").is_err());
        assert!(native_ad_unit(Action::Apply, "pub-123", "app", "name").is_err());
    }
}
