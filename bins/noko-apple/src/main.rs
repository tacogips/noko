#![forbid(unsafe_code)]

use noko_plugin_apple_cli_full as cli;

#[cfg(feature = "mock-provider")]
mod mock_osa;
use std::{path::PathBuf, sync::Arc};

fn main() -> std::process::ExitCode {
    let _canonical_info_plist = noko_plugin_apple_notifier_helper::APPLE_INFO_PLIST;
    let args = std::env::args().skip(1).collect::<Vec<_>>();
    let env: std::collections::BTreeMap<String, String> = std::env::vars().collect();
    let home = env
        .get("HOME")
        .map(std::path::PathBuf::from)
        .unwrap_or_default();
    let native =
        <dyn noko_plugin_apple_native::NativeCapabilities>::default_platform_with_home(home);
    let mut secrets = Vec::new();
    if let Some(index) = args
        .windows(2)
        .position(|pair| pair == ["file", "download"])
    {
        if let Some(token) = args.get(index + 2) {
            secrets.push(token.clone());
        }
        if let Ok(configured_env) = cli::environment_for_args(&args, &env)
            && let Ok(config) = cli::config::AppleConfig::load(&configured_env)
        {
            secrets.push(config.storage.download_secret);
        }
    }
    let response = if let Some(response) = cli::preflight(&args, &env) {
        response
    } else {
        match cli::environment_for_args(&args, &env) {
            Ok(configured_env) => match dependencies(&args, &configured_env, native) {
                Ok(deps) => {
                    secrets.push(deps.config.storage.download_secret.clone());
                    cli::dispatch_with_deps(&args, &configured_env, deps)
                }
                Err(err) => cli::error(err, false),
            },
            Err(err) => cli::error(err, false),
        }
    };
    let response = if response.output.starts_with('{') {
        match cli::protect_response(response, &secrets) {
            Ok(response) => response,
            Err(_) => {
                eprintln!("response redaction failed");
                return std::process::ExitCode::from(2);
            }
        }
    } else {
        response
    };
    if response.exit_code == 0 {
        println!("{}", response.output);
    } else {
        eprintln!("{}", response.output);
    }
    std::process::ExitCode::from(response.exit_code)
}

fn dependencies(
    args: &[String],
    env: &std::collections::BTreeMap<String, String>,
    native: Box<dyn noko_plugin_apple_native::NativeCapabilities>,
) -> Result<cli::read::AppleDeps, cli::core::AppleError> {
    use cli::{
        config::AppleConfig,
        filestore::{CacheStore, HmacKeyCodec, KeyCodec},
        read::{notes::SystemOsaRunner, notifications::HelperTransport},
    };
    let configured_env = cli::environment_for_args(args, env)?;
    let config = AppleConfig::load(&configured_env)?;
    let home = PathBuf::from(env.get("HOME").ok_or_else(|| {
        cli::core::AppleError::coded(
            cli::core::ErrorCode::InvalidConfig,
            "Home directory is unavailable",
        )
    })?);
    let prefix = std::env::current_exe()
        .ok()
        .and_then(|path| {
            path.parent()
                .and_then(|bin| bin.parent())
                .map(std::path::Path::to_path_buf)
        })
        .unwrap_or_default();
    let notifier = HelperTransport::discover(
        config.notifications.helper_app_path.as_deref(),
        &prefix,
        &home,
    )
    .unwrap_or_else(|| HelperTransport::new(PathBuf::from("/nonexistent/noko-apple-notifier")));
    let cache = CacheStore::open(&config.storage.cache_dir)?;
    let codec: Arc<dyn KeyCodec> =
        match HmacKeyCodec::new(config.storage.download_secret.as_bytes()) {
            Ok(codec) => Arc::new(codec),
            Err(_) => Arc::new(DisabledCodec),
        };
    let osa: Arc<dyn cli::read::notes::OsaRunner> = {
        #[cfg(feature = "mock-provider")]
        if let Some(origin) = env.get("NOKO_APPLE_MOCK_ORIGIN") {
            Arc::new(mock_osa::MockOsa::new(origin)?)
        } else {
            Arc::new(SystemOsaRunner)
        }
        #[cfg(not(feature = "mock-provider"))]
        Arc::new(SystemOsaRunner)
    };
    Ok(cli::read::AppleDeps {
        native: Arc::from(native),
        osa,
        notifier: Arc::new(notifier),
        cache,
        key_codec: codec,
        clock: Arc::new(|| {
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_or(0, |v| i64::try_from(v.as_secs()).unwrap_or(i64::MAX))
        }),
        mail_store_path: config
            .mail
            .mail_root
            .clone()
            .unwrap_or_else(|| home.join("Library/Mail")),
        config,
    })
}

struct DisabledCodec;
impl cli::filestore::KeyCodec for DisabledCodec {
    fn sign(&self, _: &cli::filestore::DownloadKey) -> Result<String, cli::core::AppleError> {
        Err(invalid_key())
    }
    fn verify(
        &self,
        _: &str,
        _: i64,
    ) -> Result<cli::filestore::DownloadKey, cli::core::AppleError> {
        Err(invalid_key())
    }
}
fn invalid_key() -> cli::core::AppleError {
    cli::core::AppleError::coded(
        cli::core::ErrorCode::InvalidDownloadKey,
        "Invalid download key",
    )
}
