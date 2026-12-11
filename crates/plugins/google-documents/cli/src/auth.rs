use std::path::Path;

use noko_google_auth::{
    bootstrap::Bootstrap,
    env::{self, ExternalSource},
    gcloud::TokioProcessRunner,
    product::GoogleProduct,
    storage::{FsafePrivateStorage, PrivateStorage, StorageError},
};
use noko_plugin_gdocs_core::{DocProduct, DocRole};
use noko_tool_kit::EnvMap;

fn product(value: DocProduct) -> GoogleProduct {
    match value {
        DocProduct::Docs => GoogleProduct::Docs,
        DocProduct::Sheets => GoogleProduct::Sheets,
        DocProduct::Drive => GoogleProduct::Drive,
    }
}

fn path(env: &EnvMap, product: DocProduct, role: DocRole) -> Result<std::path::PathBuf, ()> {
    let role = match role {
        DocRole::Reader => "reader",
        DocRole::Writer => "writer",
    };
    let bootstrap = Bootstrap::resolve(
        product.into_google(),
        role,
        None,
        None,
        env,
        FsafePrivateStorage::default(),
        TokioProcessRunner,
    )
    .map_err(|_| ())?;
    Ok(bootstrap.profile_dir.join("token.json"))
}

trait IntoGoogle {
    fn into_google(self) -> GoogleProduct;
}
impl IntoGoogle for DocProduct {
    fn into_google(self) -> GoogleProduct {
        product(self)
    }
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum CredentialError {
    Missing,
    Invalid,
}

fn decode(data: &[u8]) -> Result<String, CredentialError> {
    let value: serde_json::Value =
        serde_json::from_slice(data).map_err(|_| CredentialError::Invalid)?;
    if let Some(expires) = value.get("expires_at").and_then(serde_json::Value::as_u64) {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_err(|_| CredentialError::Invalid)?
            .as_secs();
        if expires <= now.saturating_add(60) {
            return Err(CredentialError::Missing);
        }
    }
    value
        .get("access_token")
        .and_then(serde_json::Value::as_str)
        .filter(|v| !v.is_empty())
        .map(str::to_owned)
        .ok_or(CredentialError::Invalid)
}

pub(crate) fn is_supplied(env: &EnvMap, doc: DocProduct) -> bool {
    env::explicit_credential(env, product(doc), None)
        .ok()
        .flatten()
        .is_some()
}

pub(crate) fn credential(
    env: &EnvMap,
    doc: DocProduct,
    role: DocRole,
) -> Result<String, CredentialError> {
    let storage = FsafePrivateStorage::default();
    let read = |path: &Path| {
        storage.read(path).map_err(|error| match error {
            StorageError::NotFound => CredentialError::Missing,
            _ => CredentialError::Invalid,
        })
    };
    match env::explicit_credential(env, product(doc), None).map_err(|_| CredentialError::Invalid)? {
        Some((ExternalSource::AccessToken, value)) if !value.is_empty() => Ok(value.to_owned()),
        Some((ExternalSource::TokenStoreJson, value)) => decode(value.as_bytes()),
        Some((ExternalSource::TokenStorePath, value)) => decode(&read(Path::new(value))?),
        Some(_) => Err(CredentialError::Invalid),
        None => decode(&read(
            &path(env, doc, role).map_err(|_| CredentialError::Missing)?,
        )?),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture() -> (tempfile::TempDir, EnvMap, std::path::PathBuf) {
        let root = tempfile::tempdir().unwrap();
        let env = EnvMap::from([
            ("HOME".into(), root.path().to_string_lossy().into_owned()),
            (
                "XDG_STATE_HOME".into(),
                root.path().to_string_lossy().into_owned(),
            ),
        ]);
        let token_path = path(&env, DocProduct::Docs, DocRole::Reader).unwrap();
        use std::os::unix::fs::DirBuilderExt;
        std::fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(token_path.parent().unwrap())
            .unwrap();
        (root, env, token_path)
    }

    fn write_token(path: &Path, json: &str) {
        FsafePrivateStorage::default()
            .write(path, json.as_bytes())
            .unwrap();
    }

    #[test]
    fn token_store_path_is_read_and_profile_is_used_without_explicit_credentials() {
        let (_root, mut env, token_path) = fixture();
        write_token(&token_path, r#"{"access_token":"profile-fixture"}"#);
        assert_eq!(
            credential(&env, DocProduct::Docs, DocRole::Reader).as_deref(),
            Ok("profile-fixture")
        );
        let explicit_path = token_path.with_file_name("explicit.json");
        write_token(&explicit_path, r#"{"access_token":"path-fixture"}"#);
        env.insert(
            "NOKO_GOOGLE_DOCS_TOKEN_STORE_PATH".into(),
            explicit_path.to_string_lossy().into_owned(),
        );
        assert_eq!(
            credential(&env, DocProduct::Docs, DocRole::Reader).as_deref(),
            Ok("path-fixture")
        );
    }

    #[test]
    fn expired_profile_token_is_missing_and_explicit_values_override_profile() {
        let (_root, mut env, token_path) = fixture();
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs();
        write_token(
            &token_path,
            &format!(
                r#"{{"access_token":"stale-fixture","expires_at":{}}}"#,
                now + 60
            ),
        );
        assert_eq!(
            credential(&env, DocProduct::Docs, DocRole::Reader),
            Err(CredentialError::Missing)
        );
        write_token(&token_path, r#"{"access_token":"profile-fixture"}"#);
        for (key, value, expected) in [
            (
                "NOKO_GOOGLE_DOCS_ACCESS_TOKEN",
                "explicit-fixture",
                "explicit-fixture",
            ),
            (
                "NOKO_GOOGLE_DOCS_TOKEN_STORE_JSON",
                r#"{"access_token":"json-fixture"}"#,
                "json-fixture",
            ),
        ] {
            env.insert(key.into(), value.into());
            assert_eq!(
                credential(&env, DocProduct::Docs, DocRole::Reader).as_deref(),
                Ok(expected)
            );
            env.remove(key);
        }
    }

    #[test]
    fn explicit_empty_and_conflicting_credentials_fail_closed() {
        let env = EnvMap::from([("NOKO_GOOGLE_DOCS_ACCESS_TOKEN".into(), "".into())]);
        assert!(credential(&env, DocProduct::Docs, DocRole::Reader).is_err());
        let env = EnvMap::from([
            ("NOKO_GOOGLE_DOCS_ACCESS_TOKEN".into(), "synthetic".into()),
            ("NOKO_GOOGLE_DOCS_TOKEN_STORE_JSON".into(), "{}".into()),
        ]);
        assert!(credential(&env, DocProduct::Docs, DocRole::Reader).is_err());
    }

    #[test]
    fn explicit_access_and_token_json_are_selected() {
        let env = EnvMap::from([("NOKO_GOOGLE_DOCS_ACCESS_TOKEN".into(), "synthetic".into())]);
        assert_eq!(
            credential(&env, DocProduct::Docs, DocRole::Reader).as_deref(),
            Ok("synthetic")
        );
        let env = EnvMap::from([(
            "NOKO_GOOGLE_DOCS_TOKEN_STORE_JSON".into(),
            r#"{"access_token":"synthetic-json"}"#.into(),
        )]);
        assert_eq!(
            credential(&env, DocProduct::Docs, DocRole::Reader).as_deref(),
            Ok("synthetic-json")
        );
    }
}
