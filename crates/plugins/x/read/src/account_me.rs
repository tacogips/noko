//! The authenticated account profile returned by X.

use noko_plugin_x_core::{auth::encode_request_query, memory::UserMetadata};
use serde::Serialize;
use serde_json::Value;

/// Fixed X API route for the user identified by a user-context credential.
pub const ACCOUNT_ME_PATH: &str = "/2/users/me";

pub(crate) fn request_target() -> String {
    let query = encode_request_query(&[("user.fields", "id,name,username")]);
    format!("{ACCOUNT_ME_PATH}?{query}")
}

/// The three account profile fields exposed by the X GraphQL reader.
#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct AccountProfile {
    /// Decimal X user identifier.
    pub id: String,
    /// Account username.
    pub username: String,
    /// Account display name.
    pub name: String,
}

impl AccountProfile {
    /// Validate a provider profile and discard additional response fields.
    pub fn from_provider_payload(payload: Value) -> Result<Self, &'static str> {
        let invalid = "accountMe provider profile is invalid";
        let field = |name| {
            payload
                .get("data")
                .and_then(|data| data.get(name))
                .and_then(Value::as_str)
                .ok_or(invalid)
        };
        let id = field("id")?.to_owned();
        let username = field("username")?.to_owned();
        let name = field("name")?.to_owned();
        UserMetadata::new(id.clone(), username.clone(), Some(name.clone())).map_err(|_| invalid)?;
        Ok(Self { id, username, name })
    }
}
