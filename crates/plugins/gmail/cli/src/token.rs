use noko_google_auth::{
    bootstrap::{Bootstrap, GoogleTokenPaths},
    client_config::validate_full_client,
    env::{self, ClientSource, ExternalSource},
    gcloud::TokioProcessRunner,
    product::GoogleProduct,
    storage::{FsafePrivateStorage, PrivateStorage},
};
use std::{path::Path, sync::Arc};
use tokio_util::sync::CancellationToken;

#[derive(Debug)]
pub struct AuthenticationRequired;

/// Select the Gmail credential through the journaled provider.
pub async fn token(
    env: &noko_tool_kit::EnvMap,
    mode: noko_plugin_gmail_core::GmailMode,
    cancel: CancellationToken,
) -> Result<String, AuthenticationRequired> {
    if let Some((ExternalSource::AccessToken, value)) =
        env::explicit_credential(env, GoogleProduct::Gmail, None)
            .map_err(|_| AuthenticationRequired)?
    {
        if value.is_empty() {
            return Err(AuthenticationRequired);
        }
        return Ok(value.to_owned());
    }
    let storage = Arc::new(FsafePrivateStorage::default());
    let bootstrap = Bootstrap::resolve(
        GoogleProduct::Gmail,
        match mode {
            noko_plugin_gmail_core::GmailMode::Reader => "reader",
            noko_plugin_gmail_core::GmailMode::Draft => "draft",
            noko_plugin_gmail_core::GmailMode::Sender => "sender",
            noko_plugin_gmail_core::GmailMode::Threads => "threads",
            noko_plugin_gmail_core::GmailMode::MessageBox => "message-box",
        },
        None,
        None,
        env,
        FsafePrivateStorage::default(),
        TokioProcessRunner,
    )
    .map_err(|_| AuthenticationRequired)?;
    let source = env::oauth_client_source(env, GoogleProduct::Gmail, None)
        .map_err(|_| AuthenticationRequired)?
        .ok_or(AuthenticationRequired)?;
    let bytes = match source {
        ClientSource::Json(value) => value.as_bytes().to_vec(),
        ClientSource::Path(path) => storage
            .read(Path::new(path))
            .map_err(|_| AuthenticationRequired)?,
    };
    let client = validate_full_client(&bytes).map_err(|_| AuthenticationRequired)?;
    let paths = GoogleTokenPaths {
        stored: bootstrap.profile_dir.join("token.json"),
        legacy: env::legacy_xdg_directory(env, GoogleProduct::Gmail, true)
            .map_err(|_| AuthenticationRequired)?
            .join("token.json"),
        revocation_sentinel: bootstrap.profile_dir.join("token.revoked"),
    };
    let root = noko_fsafe::Root::open(&bootstrap.profile_dir, true, None)
        .map_err(|_| AuthenticationRequired)?;
    let locks = noko_fsafe::Root::open(&bootstrap.profile_dir, true, None)
        .map_err(|_| AuthenticationRequired)?;
    let store = Arc::new(
        noko_plugin_gmail_core::token_store::TokenStore::new(root, locks, "token.json", None)
            .map_err(|_| AuthenticationRequired)?,
    );
    let (_, provider) = noko_plugin_gmail_core::token_provider::production_journaled_provider(
        env, None, paths, &client, storage, store, cancel,
    )
    .await
    .map_err(|_| AuthenticationRequired)?;
    provider
        .token(false)
        .await
        .map(|s| s.expose_secret().to_owned())
        .map_err(|_| AuthenticationRequired)
}
