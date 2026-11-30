//! Host identity reflected in authenticated GraphQL responses.

use std::path::Path;

use http::HeaderValue;
use noko_fsafe::{OwnerCheck, Root, check_owner_policy, current_euid};
use serde::Deserialize;
use serde_json::{Map, Value, json};
use uuid::Uuid;

pub const SERVER_ID_HEADER: &str = "x-noko-server-id";

/// Trusted server identity supplied by the host from its persisted configuration.
#[derive(Debug, Clone)]
pub struct ServerIdentity {
    id: String,
    name: String,
    header: HeaderValue,
}

/// An invalid host server identity.
#[derive(Debug, thiserror::Error)]
#[error("invalid server identity")]
pub struct ServerIdentityError;

impl ServerIdentity {
    pub fn new(id: Uuid, name: impl Into<String>) -> Result<Self, ServerIdentityError> {
        let name = name.into();
        if id.get_version_num() != 4
            || name.trim().is_empty()
            || name.len() > 200
            || name.chars().any(char::is_control)
        {
            return Err(ServerIdentityError);
        }
        let id = id.to_string();
        let header = HeaderValue::from_str(&id).map_err(|_| ServerIdentityError)?;
        Ok(Self { id, name, header })
    }

    /// Load the identity from the host's private, canonical application root.
    ///
    /// The pairing lifecycle owns creation. Loading never creates or replaces it.
    pub fn load(app_root: &Path) -> Result<Self, ServerIdentityError> {
        if !app_root.is_absolute() || app_root == Path::new("/") {
            return Err(ServerIdentityError);
        }
        let root = Root::open(app_root, true, None).map_err(|_| ServerIdentityError)?;
        let info = root.stat_at("").map_err(|_| ServerIdentityError)?.info;
        check_owner_policy(
            &info,
            &OwnerCheck {
                want_dir: true,
                allowed_perm: Some(0o700),
                require_single_link: false,
            },
            current_euid(),
        )
        .map_err(|_| ServerIdentityError)?;
        let bytes = root
            .read_file_checked(
                "server-identity.json",
                4096,
                &OwnerCheck {
                    want_dir: false,
                    allowed_perm: Some(0o600),
                    require_single_link: true,
                },
            )
            .map_err(|_| ServerIdentityError)?;
        let IdentityFile { server_id, name } =
            serde_json::from_slice(&bytes).map_err(|_| ServerIdentityError)?;
        Self::new(
            Uuid::parse_str(&server_id).map_err(|_| ServerIdentityError)?,
            name,
        )
    }

    pub(crate) fn add_origin(&self, value: &mut Value) {
        let Some(value) = value.as_object_mut() else {
            return;
        };
        let extensions = value
            .entry("extensions")
            .or_insert_with(|| Value::Object(Map::new()));
        if let Some(extensions) = extensions.as_object_mut() {
            extensions.insert(
                "origin".into(),
                json!({"serverId":self.id, "serverName":self.name}),
            );
        }
    }

    pub(crate) fn id_header(&self) -> HeaderValue {
        self.header.clone()
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct IdentityFile {
    server_id: String,
    name: String,
}
