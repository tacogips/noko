//! Fail-closed authorization for Instagram messaging operations.
use noko_plugin_instagram_core::transport::LoginMode;

/// Supported messaging operation classes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MessagingOperation {
    Read,
    Send,
    PrivateReply,
    React,
    SenderAction,
    UploadAttachment,
    Profile,
}

/// Require the scopes for the login and operation, and the optional human-agent feature.
pub fn authorize_messaging(
    login: LoginMode,
    operation: MessagingOperation,
    scopes: &[String],
    features: &[String],
    human_agent: bool,
) -> Result<(), &'static str> {
    let private = operation == MessagingOperation::PrivateReply;
    let required: &[&str] = match (login, private) {
        (LoginMode::Instagram, false) => &[
            "instagram_business_basic",
            "instagram_business_manage_messages",
        ],
        (LoginMode::Instagram, true) => &[
            "instagram_business_basic",
            "instagram_business_manage_comments",
        ],
        (LoginMode::Facebook, false) => &[
            "instagram_basic",
            "instagram_manage_messages",
            "pages_manage_metadata",
        ],
        (LoginMode::Facebook, true) => &[
            "instagram_basic",
            "instagram_manage_comments",
            "pages_read_engagement",
        ],
    };
    if required
        .iter()
        .any(|needed| !scopes.iter().any(|scope| scope == needed))
        || (human_agent && !features.iter().any(|feature| feature == "human_agent"))
    {
        return Err("PERMISSION_DENIED");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn scopes_and_feature_gate_all_operations() {
        let all = [
            MessagingOperation::Read,
            MessagingOperation::Send,
            MessagingOperation::PrivateReply,
            MessagingOperation::React,
            MessagingOperation::SenderAction,
            MessagingOperation::UploadAttachment,
            MessagingOperation::Profile,
        ];
        for login in [LoginMode::Instagram, LoginMode::Facebook] {
            for op in all {
                assert!(authorize_messaging(login, op, &[], &[], false).is_err());
                let scopes = match (login, op == MessagingOperation::PrivateReply) {
                    (LoginMode::Instagram, false) => vec![
                        "instagram_business_basic",
                        "instagram_business_manage_messages",
                    ],
                    (LoginMode::Instagram, true) => vec![
                        "instagram_business_basic",
                        "instagram_business_manage_comments",
                    ],
                    (LoginMode::Facebook, false) => vec![
                        "instagram_basic",
                        "instagram_manage_messages",
                        "pages_manage_metadata",
                    ],
                    (LoginMode::Facebook, true) => vec![
                        "instagram_basic",
                        "instagram_manage_comments",
                        "pages_read_engagement",
                    ],
                }
                .into_iter()
                .map(str::to_owned)
                .collect::<Vec<_>>();
                assert!(authorize_messaging(login, op, &scopes, &[], false).is_ok());
                assert!(authorize_messaging(login, op, &scopes, &[], true).is_err());
                assert!(
                    authorize_messaging(login, op, &scopes, &["human_agent".into()], true).is_ok()
                );
            }
        }
    }
}
