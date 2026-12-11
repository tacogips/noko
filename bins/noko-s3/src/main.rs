#![forbid(unsafe_code)]
use noko_plugin_s3_cli::{CliDeps, CliError};
use noko_plugin_s3_config::{BackendConfig, S3Config};
use noko_plugin_s3_core::Backend;
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

struct Production;
impl CliDeps for Production {
    fn backend(&self, config: &S3Config) -> Result<Arc<dyn Backend>, CliError> {
        match &config.backend {
            BackendConfig::Posix(c) => Ok(Arc::new(
                noko_plugin_s3_backend_posix::PosixBackend::open(
                    &c.root_dir,
                    c.layout_policy,
                    c.durability_mode,
                )
                .map_err(|_| CliError::Backend)?
                .with_max_object_bytes(config.limits.max_object_bytes),
            )),
            BackendConfig::S3(c) => {
                let path = config
                    .credentials
                    .upstream_file
                    .as_deref()
                    .ok_or(CliError::Credentials)?;
                let credentials = noko_plugin_s3_credfile::load_upstream_file(path)
                    .map_err(|_| CliError::Credentials)?;
                Ok(Arc::new(
                    noko_plugin_s3_backend_upstream::UpstreamBackend::new(
                        c.clone(),
                        credentials,
                        config.limits.max_xml_bytes,
                        config.limits.max_object_bytes,
                    )
                    .map_err(|_| CliError::Backend)?,
                ))
            }
            BackendConfig::Samba(c) => {
                let backend =
                    noko_plugin_s3_backend_smb::SmbBackend::production(c).map_err(|error| {
                        eprintln!("{error}");
                        CliError::Backend
                    })?;
                Ok(Arc::new(backend))
            }
        }
    }
}

#[tokio::main]
async fn main() {
    let args = std::env::args().skip(1).collect::<Vec<_>>();
    let env = std::env::vars().collect();
    let cancel = CancellationToken::new();
    let signal = cancel.clone();
    let task = tokio::spawn(async move {
        #[cfg(unix)]
        {
            if let Ok(mut term) =
                tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
            {
                tokio::select! { _ = tokio::signal::ctrl_c() => {}, _ = term.recv() => {} }
            } else {
                let _ = tokio::signal::ctrl_c().await;
            }
        }
        #[cfg(not(unix))]
        {
            let _ = tokio::signal::ctrl_c().await;
        }
        signal.cancel();
    });
    let code = noko_plugin_s3_cli::run(&args, &env, &Production, cancel).await;
    task.abort();
    std::process::exit(code);
}
