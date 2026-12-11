use std::collections::BTreeMap;

pub(crate) use noko_plugin_apple_cli::{environment_for_args, error, protect_response};

#[must_use]
pub(crate) fn preflight(
    args: &[String],
    env: &BTreeMap<String, String>,
) -> Option<noko_plugin_apple_cli::Response> {
    noko_plugin_apple_cli::preflight(noko_plugin_apple_core::AppleRole::Reader, args, env)
}
pub(crate) use noko_plugin_apple_config as config;
pub(crate) use noko_plugin_apple_core as core;
pub(crate) use noko_plugin_apple_filestore as filestore;
pub(crate) use noko_plugin_apple_read as read;

/// Dispatch with the dependencies supplied by the composition root.
#[must_use]
pub(crate) fn dispatch_with_deps(
    args: &[String],
    env: &BTreeMap<String, String>,
    deps: read::AppleDeps,
) -> noko_plugin_apple_cli::Response {
    let mut deps = deps;
    let configured_env = match environment_for_args(args, env) {
        Ok(value) => value,
        Err(err) => return noko_plugin_apple_cli::error(err, false),
    };
    if configured_env.get("NOKO_APPLE_CONFIG") != env.get("NOKO_APPLE_CONFIG") {
        let config = match config::AppleConfig::load(&configured_env) {
            Ok(value) => value,
            Err(err) => return noko_plugin_apple_cli::error(err, false),
        };
        deps.cache = match filestore::CacheStore::open(&config.storage.cache_dir) {
            Ok(value) => value,
            Err(err) => return noko_plugin_apple_cli::error(err, false),
        };
        deps.key_codec =
            match filestore::HmacKeyCodec::new(config.storage.download_secret.as_bytes()) {
                Ok(value) => std::sync::Arc::new(value),
                Err(err) => return noko_plugin_apple_cli::error(err, false),
            };
        deps.config = config;
    }
    let native = deps.native.clone();
    match read::ReaderRegistry::new(deps) {
        Ok(registry) => noko_plugin_apple_cli::dispatch(
            noko_plugin_apple_core::AppleRole::Reader,
            args,
            env,
            native.as_ref(),
            &registry,
        ),
        Err(err) => noko_plugin_apple_cli::error(err, false),
    }
}

#[cfg(test)]
mod tests {
    use super::{config, core, dispatch_with_deps, filestore, read};
    use noko_plugin_apple_native::{NativeCapabilities, PermissionEntry};
    use read::notes::{OsaError, OsaRunner};
    use read::notifications::{NotifierTransport, Request, Response};
    use std::{future::Future, pin::Pin, sync::Arc};

    struct Fake;
    impl NativeCapabilities for Fake {
        fn permissions_status(&self) -> Result<Vec<PermissionEntry>, core::AppleError> {
            Ok(Vec::new())
        }
    }
    impl OsaRunner for Fake {
        fn run<'a>(
            &'a self,
            _: &'a str,
        ) -> Pin<Box<dyn Future<Output = Result<String, OsaError>> + Send + 'a>> {
            Box::pin(async { Ok("[]".into()) })
        }
    }
    impl NotifierTransport for Fake {
        fn call(&self, _: &Request) -> Result<Response, core::AppleError> {
            Err(core::AppleError::PlatformUnavailable)
        }
    }

    #[test]
    fn reader_composition_rejects_mutations_and_hidden_audio() {
        let dir = tempfile::tempdir().unwrap();
        let mut config = config::AppleConfig::default();
        config.storage.cache_dir = dir.path().to_owned();
        config.storage.download_secret = "a".repeat(32);
        let deps = || read::AppleDeps {
            native: Arc::new(Fake),
            osa: Arc::new(Fake),
            notifier: Arc::new(Fake),
            config: config.clone(),
            cache: filestore::CacheStore::open(dir.path()).unwrap(),
            key_codec: Arc::new(
                filestore::HmacKeyCodec::new(config.storage.download_secret.as_bytes()).unwrap(),
            ),
            clock: Arc::new(|| 0),
            mail_store_path: dir.path().join("mail"),
        };
        for entry in noko_plugin_apple_schema::AppleSchema::for_role(core::AppleRole::Full)
            .entries()
            .iter()
            .filter(|entry| entry.kind == noko_plugin_apple_gql::OperationKind::Mutation)
        {
            let args = vec![
                "graphql".to_owned(),
                "--query".to_owned(),
                format!("mutation {{ {} }}", entry.name),
            ];
            let response = dispatch_with_deps(&args, &Default::default(), deps());
            assert_eq!(response.exit_code, 4, "{}: {}", entry.name, response.output);
            assert!(response.output.contains("WRITE_DISABLED_IN_READER"));
        }
        for command in ["__phone-audio-player", "__phone-audio-listener"] {
            let response = dispatch_with_deps(&[command.to_owned()], &Default::default(), deps());
            assert_eq!(response.exit_code, 2, "{}", response.output);
            assert!(response.output.contains("INVALID_ARGUMENT"));
        }
    }
}
