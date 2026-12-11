#![forbid(unsafe_code)]

/// Dispatch the standalone reader CLI with an explicit environment snapshot.
#[must_use]
pub fn dispatch(args: &[String], env: &noko_tool_kit::EnvMap) -> noko_plugin_apple_cli::Response {
    noko_plugin_apple_cli::dispatch_legacy(noko_plugin_apple_core::AppleRole::Reader, args, env)
}

/// Dispatch using the native adapter supplied by the composition root.
#[must_use]
pub fn dispatch_with_native(
    args: &[String],
    env: &noko_tool_kit::EnvMap,
    native: &dyn noko_plugin_apple_native::NativeCapabilities,
) -> noko_plugin_apple_cli::Response {
    noko_plugin_apple_cli::dispatch_with_native(
        noko_plugin_apple_core::AppleRole::Reader,
        args,
        env,
        native,
    )
}

pub use noko_plugin_apple_cli::{environment_for_args, error, protect_response};

#[must_use]
pub fn preflight(
    args: &[String],
    env: &noko_tool_kit::EnvMap,
) -> Option<noko_plugin_apple_cli::Response> {
    noko_plugin_apple_cli::preflight(noko_plugin_apple_core::AppleRole::Reader, args, env)
}
pub use noko_plugin_apple_config as config;
pub use noko_plugin_apple_core as core;
pub use noko_plugin_apple_filestore as filestore;
pub use noko_plugin_apple_read as read;

/// Dispatch with the dependencies supplied by the composition root.
#[must_use]
pub fn dispatch_with_deps(
    args: &[String],
    env: &noko_tool_kit::EnvMap,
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
