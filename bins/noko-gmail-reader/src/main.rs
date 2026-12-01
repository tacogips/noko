#![forbid(unsafe_code)]

mod reader_command;

#[cfg(not(test))]
use std::time::Duration;
use std::{path::Path, sync::Arc};

use noko_google_auth::{
    SecretString,
    bootstrap::{Bootstrap, GoogleTokenPaths, production_token_provider},
    client_config::validate_full_client,
    env::{self, ClientSource, ExternalSource},
    gcloud::TokioProcessRunner,
    product::GoogleProduct,
    storage::{FsafePrivateStorage, PrivateStorage},
};
use tokio_util::sync::CancellationToken;

async fn token(env: &noko_tool_kit::EnvMap, cancel: CancellationToken) -> Result<SecretString, ()> {
    if let Some((ExternalSource::AccessToken, value)) =
        env::explicit_credential(env, GoogleProduct::Gmail, None).map_err(|_| ())?
    {
        if value.is_empty() {
            return Err(());
        }
        return Ok(SecretString::new(value));
    }
    let storage = Arc::new(FsafePrivateStorage::default());
    let bootstrap = Bootstrap::resolve(
        GoogleProduct::Gmail,
        "reader",
        None,
        None,
        env,
        FsafePrivateStorage::default(),
        TokioProcessRunner,
    )
    .map_err(|_| ())?;
    let source = env::oauth_client_source(env, GoogleProduct::Gmail, None)
        .map_err(|_| ())?
        .ok_or(())?;
    let bytes = match source {
        ClientSource::Json(value) => value.as_bytes().to_vec(),
        ClientSource::Path(path) => storage.read(Path::new(path)).map_err(|_| ())?,
    };
    let client = validate_full_client(&bytes).map_err(|_| ())?;
    let paths = GoogleTokenPaths {
        stored: bootstrap.profile_dir.join("token.json"),
        legacy: env::legacy_xdg_directory(env, GoogleProduct::Gmail, true)
            .map_err(|_| ())?
            .join("token.json"),
        revocation_sentinel: bootstrap.profile_dir.join("token.revoked"),
    };
    let (_, provider) = production_token_provider(
        env,
        GoogleProduct::Gmail,
        None,
        paths,
        &client,
        storage,
        cancel,
    )
    .await
    .map_err(|_| ())?;
    provider.token(false).await.map_err(|_| ())
}

#[tokio::main]
pub(crate) async fn main() -> std::process::ExitCode {
    #[cfg(not(test))]
    let args: Vec<String> = std::env::args().skip(1).collect();
    #[cfg(test)]
    let args: Vec<String> = (1..=4)
        .map(|i| std::env::var(format!("NOKO_TEST_ARG_{i}")).expect("fixture argument is required"))
        .collect();
    if let [command, operation, flag, id] = args.as_slice()
        && command == "message"
        && operation == "get"
        && flag == "--id"
    {
        if noko_plugin_gmail_core::message::message_url(id).is_err() {
            eprintln!("invalid message ID");
            return std::process::ExitCode::from(2);
        }
        let cancel = CancellationToken::new();
        let env = std::env::vars().collect();
        let Ok(token) = token(&env, cancel.clone()).await else {
            eprintln!("Gmail authentication required");
            return std::process::ExitCode::from(3);
        };
        #[cfg(not(test))]
        let client = noko_plugin_gmail_core::client::GmailHttpClient::new(Duration::from_secs(30));
        #[cfg(test)]
        let client = crate::test_client();
        match reader_command::execute(&args, token.expose_secret(), &client, &cancel).await {
            Ok(output) => {
                println!("{output}");
                return std::process::ExitCode::SUCCESS;
            }
            Err(error) => {
                eprintln!("{error}");
                return std::process::ExitCode::from(
                    if matches!(
                        error,
                        noko_plugin_gmail_core::message::MessageError::AuthRequired
                    ) {
                        3
                    } else {
                        6
                    },
                );
            }
        }
    }
    #[cfg(test)]
    panic!("reader fixture requires message get arguments");
    #[cfg(not(test))]
    let response =
        noko_plugin_gmail_cli::dispatch(noko_plugin_gmail_core::GmailMode::Reader, &args);
    #[cfg(not(test))]
    if response.exit_code == 0 {
        println!("{}", response.output);
    } else {
        eprintln!("{}", response.output);
    }
    #[cfg(not(test))]
    std::process::ExitCode::from(response.exit_code)
}

#[cfg(test)]
#[allow(dead_code)]
fn test_client() -> noko_plugin_gmail_core::client::GmailHttpClient {
    panic!("the reader process fixture is hosted by Gmail core tests")
}
