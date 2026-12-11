#![forbid(unsafe_code)]

use noko_plugin_s3_app::{Application, TelemetrySink};
use noko_plugin_s3_config::{ConfigError, S3Config, load_from_path};
use noko_plugin_s3_core::Backend;
use noko_plugin_s3_credfile::{load_inbound_file, load_pagination_file};
use noko_plugin_s3_server::S3Server;
use std::{collections::BTreeMap, path::PathBuf, sync::Arc};
use tokio_util::sync::CancellationToken;

pub type EnvMap = BTreeMap<String, String>;

/// Production composition is supplied by the executable, never by ambient state.
pub trait CliDeps {
    fn backend(&self, config: &S3Config) -> Result<Arc<dyn Backend>, CliError>;
}

/// Default dependency provider refuses all backend access.
pub struct DenyBackend;
impl CliDeps for DenyBackend {
    fn backend(&self, _: &S3Config) -> Result<Arc<dyn Backend>, CliError> {
        Err(CliError::Backend)
    }
}

#[derive(Debug)]
pub enum CliError {
    Usage,
    MissingConfig,
    InvalidConfig,
    Credentials,
    Backend,
    Server,
}
impl std::fmt::Display for CliError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Usage => "invalid command or arguments",
            Self::MissingConfig => "configuration is required or inaccessible",
            Self::InvalidConfig => "invalid configuration",
            Self::Credentials => "credentials are missing or invalid",
            Self::Backend => "storage backend unavailable",
            Self::Server => "server unavailable",
        })
    }
}

pub async fn run(
    args: &[String],
    env: &EnvMap,
    deps: &dyn CliDeps,
    cancel: CancellationToken,
) -> i32 {
    if args.len() == 1 && matches!(args[0].as_str(), "--help" | "-h") {
        println!(
            "Usage: noko-s3 <serve|check> --config <path>\nPlugin mode uses its owner configuration."
        );
        return 0;
    }
    if args.len() == 1 && args[0] == "--version" {
        println!("{}", noko_buildinfo::format_version("noko-s3"));
        return 0;
    }
    match execute(args, env, deps, cancel).await {
        Ok(()) => 0,
        Err(error) => {
            eprintln!("{error}");
            if matches!(error, CliError::Usage) {
                2
            } else {
                1
            }
        }
    }
}

async fn execute(
    args: &[String],
    env: &EnvMap,
    deps: &dyn CliDeps,
    cancel: CancellationToken,
) -> Result<(), CliError> {
    let command = args.first().map(String::as_str).ok_or(CliError::Usage)?;
    if !matches!(command, "check" | "serve") {
        return Err(CliError::Usage);
    }
    let path = if env.contains_key("NOKO_PLUGIN_ID") {
        if args.len() != 1 {
            return Err(CliError::Usage);
        }
        PathBuf::from(
            env.get("NOKO_PLUGIN_CONFIG_DIR")
                .filter(|s| !s.is_empty())
                .ok_or(CliError::MissingConfig)?,
        )
        .join("config.json")
    } else {
        if args.len() != 3
            || !matches!(args[1].as_str(), "--config" | "-c")
            || args[2].is_empty()
            || args[2].starts_with("--")
        {
            return Err(CliError::Usage);
        }
        PathBuf::from(&args[2])
    };
    let config = load_from_path(&path).map_err(|e| match e {
        ConfigError::File => CliError::MissingConfig,
        ConfigError::Invalid => CliError::InvalidConfig,
    })?;
    let inbound = load_inbound_file(
        config
            .credentials
            .inbound_file
            .as_deref()
            .ok_or(CliError::Credentials)?,
    )
    .map_err(|_| CliError::Credentials)?;
    if inbound.is_empty() {
        return Err(CliError::Credentials);
    }
    let keys = load_pagination_file(
        config
            .credentials
            .pagination_file
            .as_deref()
            .ok_or(CliError::Credentials)?,
    )
    .map_err(|_| CliError::Credentials)?;
    let backend = deps.backend(&config)?;
    if command == "check" {
        let result = backend.probe_ready().await.map_err(|_| CliError::Backend);
        backend.close().await.map_err(|_| CliError::Backend)?;
        result?;
        println!("{{\"ok\":true}}");
        return Ok(());
    }
    let telemetry = if config.telemetry.enabled {
        TelemetrySink::new(std::io::stderr())
    } else {
        TelemetrySink::default()
    };
    let app = Arc::new(
        Application::from_config(config, backend, inbound, keys, telemetry)
            .map_err(|_| CliError::InvalidConfig)?,
    );
    S3Server::bind(app)
        .await
        .map_err(|_| CliError::Server)?
        .serve(cancel)
        .await
        .map_err(|_| CliError::Server)
}
