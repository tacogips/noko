//! Bounded exchange of author metadata with the embedding runtime.

use std::{
    collections::{BTreeMap, BTreeSet},
    fmt,
};

use serde::{Deserialize, Deserializer, Serialize};
use serde_json::value::RawValue;

use crate::{
    env::EnvMap,
    error::{XError, XErrorCode},
};

const JSON_KEY: &str = "X_GW_USER_MEMORY_JSON";
const PARTS_KEY: &str = "X_GW_USER_MEMORY_PARTS";
const MAX_BYTES: usize = 800_000;
const MAX_PARTS: usize = 100;
const MAX_PART_BYTES: usize = 80_000;
const MAX_ROWS: usize = 10_000;
const LOOKUP_BYTES_PER_USER: usize = 768;

/// User fields eligible for the memory exchange.
#[derive(Clone, PartialEq, Eq, Serialize)]
pub struct UserMetadata {
    id: String,
    username: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    name: Option<String>,
}

impl UserMetadata {
    /// Validate metadata from a user row before exposing it to the cache.
    pub fn new(id: String, username: String, name: Option<String>) -> Result<Self, XError> {
        if !valid_user_id(&id)
            || !(1..=15).contains(&username.len())
            || !username
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
            || name.as_ref().is_some_and(|name| name.len() > 512)
        {
            return Err(validation("X user memory contains invalid user metadata."));
        }
        Ok(Self { id, username, name })
    }

    /// Exact provider user identifier.
    #[must_use]
    pub fn id(&self) -> &str {
        &self.id
    }

    /// Validated account username.
    #[must_use]
    pub fn username(&self) -> &str {
        &self.username
    }

    /// Optional display name.
    #[must_use]
    pub fn name(&self) -> Option<&str> {
        self.name.as_deref()
    }
}

impl fmt::Debug for UserMetadata {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("UserMetadata")
            .finish_non_exhaustive()
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct WireUser {
    id: String,
    username: String,
    #[serde(default, deserialize_with = "present_name")]
    name: Option<String>,
}

fn present_name<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<String>, D::Error> {
    String::deserialize(deserializer).map(Some)
}

/// Validated in-memory author cache, with newly learned entries tracked separately.
pub struct UserMemory {
    users: BTreeMap<String, UserMetadata>,
    added: BTreeSet<String>,
    encoded_bytes: usize,
}

impl fmt::Debug for UserMemory {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("UserMemory")
            .field("users", &self.users.len())
            .field("added", &self.added.len())
            .finish_non_exhaustive()
    }
}

impl UserMemory {
    /// Parse the supplied environment snapshot. A multipart value takes precedence.
    pub fn from_env(env: &EnvMap) -> Result<Option<Self>, XError> {
        let Some(count) = env.get(PARTS_KEY) else {
            return env
                .get(JSON_KEY)
                .map(|json| Self::from_json(json))
                .transpose();
        };
        let count = count
            .parse::<usize>()
            .ok()
            .filter(|count| (1..=MAX_PARTS).contains(count))
            .ok_or_else(|| validation("Invalid X user memory transport parts."))?;
        let mut json = String::new();
        for index in 0..count {
            let part = env
                .get(&format!("{JSON_KEY}_{index}"))
                .filter(|part| part.len() <= MAX_PART_BYTES)
                .ok_or_else(|| validation("Missing or oversized X user memory transport part."))?;
            if json.len() + part.len() > MAX_BYTES {
                return Err(invalid_array());
            }
            json.push_str(part);
        }
        Self::from_json(&json).map(Some)
    }

    /// Decode the compact or pretty JSON transport, retaining the last row per ID.
    pub fn from_json(json: &str) -> Result<Self, XError> {
        if json.len() > MAX_BYTES {
            return Err(invalid_array());
        }
        let rows: Vec<&RawValue> = serde_json::from_str(json).map_err(|_| invalid_array())?;
        if rows.len() > MAX_ROWS {
            return Err(invalid_array());
        }

        let mut users = BTreeMap::new();
        for row in rows {
            let raw = row.get();
            if !raw.starts_with('{') {
                return Err(invalid_array());
            }
            let row: WireUser = serde_json::from_str(raw).map_err(|_| invalid_array())?;
            let user = UserMetadata::new(row.id, row.username, row.name)?;
            users.insert(user.id.clone(), user);
        }
        let bytes = serde_json::to_vec(&users.values().collect::<Vec<_>>())
            .map_err(|_| invalid_array())?
            .len();
        if bytes > MAX_BYTES {
            return Err(invalid_array());
        }
        Ok(Self {
            users,
            added: BTreeSet::new(),
            encoded_bytes: bytes,
        })
    }

    /// Find cached metadata by its exact provider identifier.
    #[must_use]
    pub fn get(&self, id: &str) -> Option<&UserMetadata> {
        self.users.get(id)
    }

    /// Return available entries in stable identifier order.
    pub fn entries(&self) -> impl ExactSizeIterator<Item = &UserMetadata> {
        self.users.values()
    }

    /// Validate candidate author IDs and return unknown ones in sorted, unique order.
    pub fn unknown_ids<'a>(
        &self,
        ids: impl IntoIterator<Item = &'a str>,
    ) -> Result<Vec<&'a str>, XError> {
        let mut missing = BTreeSet::new();
        for id in ids {
            if !valid_user_id(id) {
                return Err(validation("Invalid X post author ID."));
            }
            if !self.users.contains_key(id) {
                missing.insert(id);
            }
        }
        Ok(missing.into_iter().collect())
    }

    /// Estimate how many missing users the caller may look up within the exchange budget.
    #[must_use]
    pub fn lookup_capacity(&self) -> usize {
        (MAX_ROWS - self.users.len()).min((MAX_BYTES - self.encoded_bytes) / LOOKUP_BYTES_PER_USER)
    }

    /// Record metadata for a newly resolved ID. The caller binds it to its lookup.
    ///
    /// Returns false if the ID is already known or the resulting exchange would
    /// exceed its row or byte limit.
    pub fn remember(&mut self, user: UserMetadata) -> bool {
        if self.users.len() == MAX_ROWS || self.users.contains_key(user.id()) {
            return false;
        }
        let Ok(serialized) = serde_json::to_vec(&user) else {
            return false;
        };
        let bytes = self.encoded_bytes + serialized.len() + usize::from(!self.users.is_empty());
        if bytes > MAX_BYTES {
            return false;
        }

        self.encoded_bytes = bytes;
        self.added.insert(user.id.clone());
        self.users.insert(user.id.clone(), user);
        true
    }

    /// Iterate newly learned metadata in stable identifier order.
    pub fn delta(&self) -> impl Iterator<Item = &UserMetadata> {
        self.added.iter().filter_map(|id| self.users.get(id))
    }
}

fn valid_user_id(id: &str) -> bool {
    (1..=32).contains(&id.len()) && id.bytes().all(|byte| byte.is_ascii_digit())
}

fn invalid_array() -> XError {
    validation("X user memory must be a bounded array of user metadata.")
}

fn validation(message: &'static str) -> XError {
    XError::new(XErrorCode::ValidationError, message)
}
