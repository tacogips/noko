use serde::Deserialize;
use std::{collections::BTreeMap, path::Path};
use url::Url;

#[derive(Deserialize)]
pub(crate) struct TransportConfig {
    pub matrix: Option<MatrixConfig>,
    pub wrike: Option<WrikeConfig>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct MatrixConfig {
    pub homeserver: String,
    pub room_id: Option<String>,
    pub account_id: Option<String>,
    pub local_user_id: Option<String>,
    pub access_token_environment: Option<String>,
    pub fixture_access_token: Option<String>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct WrikeConfig {
    pub folder_id: String,
    pub status_by_lifecycle: BTreeMap<String, String>,
}

impl TransportConfig {
    pub fn read(path: &Path) -> Result<Self, &'static str> {
        let contents =
            std::fs::read(path).map_err(|_| "specialist transport configuration cannot be read")?;
        serde_json::from_slice(&contents)
            .map_err(|_| "specialist transport configuration is malformed")
    }
    pub fn validate(
        &self,
        mock: bool,
        env: &noko_sandbox::EnvMap,
    ) -> Result<Option<MatrixAuth>, &'static str> {
        let Some(matrix) = &self.matrix else {
            return Ok(None);
        };
        let url =
            Url::parse(&matrix.homeserver).map_err(|_| "Matrix homeserver must be an HTTPS URL")?;
        if url.scheme() != "https"
            || url.host_str().is_none()
            || !url.username().is_empty()
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some()
        {
            return Err("Matrix homeserver must be an HTTPS URL");
        }
        let identity_error = "Matrix transport requires accountId, localUserId, and roomId";
        let required = |value: &Option<String>| {
            value
                .as_ref()
                .filter(|value| !value.trim().is_empty())
                .cloned()
        };
        let room_id = required(&matrix.room_id).ok_or(identity_error)?;
        let account_id = required(&matrix.account_id).ok_or(identity_error)?;
        let local_user_id = required(&matrix.local_user_id).ok_or(identity_error)?;
        if mock && matrix.access_token_environment.is_some() {
            return Err("mock scenario cannot select a live Matrix credential");
        }
        if !mock
            && matrix.access_token_environment.is_some()
            && matrix.fixture_access_token.is_some()
        {
            return Err("Matrix transport requires exactly one token source");
        }
        let token = match (
            &matrix.access_token_environment,
            &matrix.fixture_access_token,
        ) {
            (Some(key), None) if !key.is_empty() && !mock => {
                env.get(key).filter(|v| !v.is_empty()).cloned()
            }
            (None, Some(token)) if mock && !token.is_empty() => Some(token.clone()),
            _ => None,
        }
        .ok_or("Matrix access token is unavailable from approved secret provider")?;
        Ok(Some(MatrixAuth {
            homeserver: url,
            token,
            room_id,
            account_id,
            local_user_id,
        }))
    }
}

#[derive(Clone)]
pub(crate) struct MatrixAuth {
    pub homeserver: Url,
    pub token: String,
    pub room_id: String,
    pub account_id: String,
    pub local_user_id: String,
}
impl std::fmt::Debug for MatrixAuth {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("MatrixAuth")
            .field("homeserver", &self.homeserver)
            .field("token", &"[redacted]")
            .field("room_id", &self.room_id)
            .field("account_id", &self.account_id)
            .field("local_user_id", &self.local_user_id)
            .finish()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn configuration_errors_are_specific_and_unknown_fields_are_ignored() {
        let env = noko_sandbox::EnvMap::default();
        let base = serde_json::json!({"matrix": {"homeserver": "https://example.invalid", "roomId": "r", "accountId": "a", "localUserId": "u", "fixtureAccessToken": "invented-secret", "extra": true}, "extra": 1});
        let validate = |value: &serde_json::Value| {
            let config: TransportConfig = serde_json::from_value(value.clone()).unwrap();
            config.validate(true, &env).map(|_| ())
        };
        assert!(validate(&base).is_ok());
        for field in ["roomId", "accountId", "localUserId"] {
            for missing in [true, false] {
                let mut value = base.clone();
                let matrix = value["matrix"].as_object_mut().unwrap();
                if missing {
                    matrix.remove(field);
                } else {
                    matrix.insert(field.into(), "  ".into());
                }
                let error = validate(&value).unwrap_err();
                assert_eq!(
                    error,
                    "Matrix transport requires accountId, localUserId, and roomId"
                );
                assert!(!format!("{error:?}").contains("invented-secret"));
            }
        }
        for homeserver in ["http://example.invalid", "https://"] {
            let mut value = base.clone();
            value["matrix"]["homeserver"] = homeserver.into();
            assert_eq!(
                validate(&value).unwrap_err(),
                "Matrix homeserver must be an HTTPS URL"
            );
        }
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.json");
        assert!(matches!(
            TransportConfig::read(&path),
            Err("specialist transport configuration cannot be read")
        ));
        std::fs::write(&path, b"{ malformed").unwrap();
        assert!(matches!(
            TransportConfig::read(&path),
            Err("specialist transport configuration is malformed")
        ));
    }
    #[test]
    fn secrets_are_redacted_and_fixture_guarded() {
        let config: TransportConfig = serde_json::from_str(r#"{"matrix":{"homeserver":"https://example.invalid","roomId":"r","accountId":"a","localUserId":"u","fixtureAccessToken":"invented-secret"}}"#).unwrap();
        let env = noko_sandbox::EnvMap::default();
        assert!(config.validate(false, &env).is_err());
        let auth = config.validate(true, &env).unwrap().unwrap();
        assert!(!format!("{auth:?}").contains("invented-secret"));
        let config: TransportConfig = serde_json::from_str(r#"{"matrix":{"homeserver":"https://example.invalid","roomId":"r","accountId":"a","localUserId":"u","accessTokenEnvironment":"TOKEN"}}"#).unwrap();
        assert_eq!(
            config.validate(true, &env).unwrap_err(),
            "mock scenario cannot select a live Matrix credential"
        );
        assert_eq!(
            config.validate(false, &env).unwrap_err(),
            "Matrix access token is unavailable from approved secret provider"
        );
        let config: TransportConfig = serde_json::from_str(r#"{"matrix":{"homeserver":"https://example.invalid","roomId":"r","accountId":"a","localUserId":"u","accessTokenEnvironment":"TOKEN","fixtureAccessToken":"invented-secret"}}"#).unwrap();
        assert_eq!(
            config.validate(false, &env).unwrap_err(),
            "Matrix transport requires exactly one token source"
        );
    }
}
