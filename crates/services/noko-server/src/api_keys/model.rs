use std::fmt::Write as _;

use chrono::{DateTime, Utc};
use noko_graphql::Scope;
use serde::{Deserialize, Deserializer, Serialize, Serializer, de::Error as _};

use super::ApiKeyError;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum KeyPurpose {
    Client,
    Worker,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum GrantActivation {
    Provisional,
    Active,
    Revoked,
}

/// Caller-supplied key metadata. Every issued key requires an explicit scope.
pub struct ApiKeyIssue {
    pub name: String,
    pub purpose: KeyPurpose,
    pub worker_id: Option<String>,
    pub scope: Scope,
    pub expires_at: Option<DateTime<Utc>>,
}

/// The record visible to metadata consumers. It contains no token or digest.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ApiKeyRecord {
    pub id: String,
    pub name: String,
    pub purpose: KeyPurpose,
    #[serde(rename = "workerID", alias = "workerId")]
    pub worker_id: Option<String>,
    #[serde(deserialize_with = "time::required")]
    pub created_at: DateTime<Utc>,
    #[serde(default, deserialize_with = "time::optional")]
    pub expires_at: Option<DateTime<Utc>>,
    #[serde(default, deserialize_with = "time::optional")]
    pub revoked_at: Option<DateTime<Utc>>,
    #[serde(default = "scope::read", with = "scope")]
    pub scope: Scope,
    #[serde(default, deserialize_with = "time::optional")]
    pub last_used_at: Option<DateTime<Utc>>,
    #[serde(
        default,
        deserialize_with = "explicit_activation",
        skip_serializing_if = "Option::is_none"
    )]
    pub activation: Option<GrantActivation>,
    #[serde(default)]
    pub pairing: Option<PairingInfo>,
}

fn explicit_activation<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<GrantActivation>, D::Error> {
    GrantActivation::deserialize(deserializer).map(Some)
}

impl ApiKeyRecord {
    /// Interpret a legacy record conservatively, with explicit revocation dominant.
    #[must_use]
    pub fn effective_activation(&self) -> GrantActivation {
        if self.revoked_at.is_some() {
            GrantActivation::Revoked
        } else {
            self.activation.unwrap_or(GrantActivation::Active)
        }
    }

    pub(super) fn usable_at(&self, now: DateTime<Utc>) -> bool {
        self.effective_activation() == GrantActivation::Active
            && self.expires_at.is_none_or(|expiry| now < expiry)
    }
}

/// Metadata attached to a pairing grant, without the original secret.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct PairingInfo {
    pub client_name: String,
    #[serde(deserialize_with = "time::required")]
    pub paired_at: DateTime<Utc>,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct State {
    version: u8,
    #[serde(default = "enabled")]
    require_client_key: bool,
    pub(super) keys: Vec<StoredKey>,
    #[serde(default)]
    pairing_code: Option<LegacyPairingCode>,
}

impl Default for State {
    fn default() -> Self {
        Self {
            version: 1,
            require_client_key: true,
            keys: Vec::new(),
            pairing_code: None,
        }
    }
}

impl State {
    pub(super) fn validate(&mut self) -> Result<(), ApiKeyError> {
        use std::collections::HashSet;
        let mut ids = HashSet::new();
        let mut digests = HashSet::new();
        if self.version != 1 {
            return Err(ApiKeyError::Corrupt);
        }
        for key in &mut self.keys {
            let record = &mut key.record;
            if !valid_identifier(&record.id)
                || !valid_name(&record.name)
                || !valid_worker_binding(record.purpose, record.worker_id.as_deref())
                || !ids.insert(record.id.clone())
                || !digests.insert(key.digest.0)
            {
                return Err(ApiKeyError::Corrupt);
            }
            record.activation = Some(record.effective_activation());
        }
        Ok(())
    }
}

fn enabled() -> bool {
    true
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct LegacyPairingCode {
    digest: Digest,
    address: String,
    #[serde(with = "scope")]
    scope: Scope,
    #[serde(deserialize_with = "time::required")]
    expires_at: DateTime<Utc>,
    #[serde(default)]
    failed_attempts: u32,
    #[serde(default, deserialize_with = "time::optional")]
    used_at: Option<DateTime<Utc>>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct StoredKey {
    pub(super) record: ApiKeyRecord,
    pub(super) digest: Digest,
}

pub(super) struct Digest(pub(super) [u8; 32]);

impl Serialize for Digest {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        let mut result = String::with_capacity(64);
        for byte in self.0 {
            write!(&mut result, "{byte:02x}").map_err(serde::ser::Error::custom)?;
        }
        serializer.serialize_str(&result)
    }
}

impl<'de> Deserialize<'de> for Digest {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let encoded = String::deserialize(deserializer)?;
        if encoded.len() != 64 || !encoded.bytes().all(|byte| byte.is_ascii_hexdigit()) {
            return Err(D::Error::custom("invalid digest"));
        }
        let mut digest = [0; 32];
        for (index, byte) in digest.iter_mut().enumerate() {
            *byte = u8::from_str_radix(&encoded[index * 2..index * 2 + 2], 16)
                .map_err(|_| D::Error::custom("invalid digest"))?;
        }
        Ok(Self(digest))
    }
}

pub(super) fn valid_identifier(value: &str) -> bool {
    !value.trim().is_empty() && value.len() <= 200 && !value.chars().any(char::is_control)
}

pub(super) fn valid_name(value: &str) -> bool {
    value == value.trim() && valid_identifier(value)
}

pub(super) fn valid_worker_binding(purpose: KeyPurpose, worker: Option<&str>) -> bool {
    match purpose {
        KeyPurpose::Client => worker.is_none(),
        KeyPurpose::Worker => worker.is_some_and(valid_identifier),
    }
}

mod scope {
    use super::*;

    #[derive(Deserialize, Serialize)]
    #[serde(rename_all = "lowercase")]
    enum Stored {
        Read,
        Operate,
        Admin,
    }

    pub(super) fn read() -> Scope {
        Scope::Read
    }

    pub(super) fn deserialize<'de, D>(deserializer: D) -> Result<Scope, D::Error>
    where
        D: Deserializer<'de>,
    {
        Ok(match Option::<Stored>::deserialize(deserializer)? {
            Some(Stored::Operate) => Scope::Operate,
            Some(Stored::Admin) => Scope::Admin,
            _ => Scope::Read,
        })
    }

    pub(super) fn serialize<S>(scope: &Scope, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        let scope = match scope {
            Scope::Read => Stored::Read,
            Scope::Operate => Stored::Operate,
            Scope::Admin => Stored::Admin,
        };
        scope.serialize(serializer)
    }
}

mod time {
    use super::*;

    const FOUNDATION_EPOCH: f64 = 978_307_200.0;

    #[derive(Deserialize)]
    #[serde(untagged)]
    enum Stored {
        Iso8601(DateTime<Utc>),
        Foundation(f64),
    }

    fn convert<E: serde::de::Error>(stored: Stored) -> Result<DateTime<Utc>, E> {
        match stored {
            Stored::Iso8601(time) => Ok(time),
            Stored::Foundation(value) => {
                let micros = ((value + FOUNDATION_EPOCH) * 1_000_000.0).round();
                if !micros.is_finite() || micros < i64::MIN as f64 || micros >= i64::MAX as f64 {
                    return Err(E::custom("invalid date"));
                }
                DateTime::from_timestamp_micros(micros as i64)
                    .ok_or_else(|| E::custom("invalid date"))
            }
        }
    }

    pub(super) fn required<'de, D>(deserializer: D) -> Result<DateTime<Utc>, D::Error>
    where
        D: Deserializer<'de>,
    {
        convert(Stored::deserialize(deserializer)?)
    }

    pub(super) fn optional<'de, D>(deserializer: D) -> Result<Option<DateTime<Utc>>, D::Error>
    where
        D: Deserializer<'de>,
    {
        Option::<Stored>::deserialize(deserializer)?
            .map(convert)
            .transpose()
    }
}
