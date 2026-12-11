#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

/// Dispatch the standalone full CLI with an explicit environment snapshot.
#[must_use]
pub fn dispatch(args: &[String], env: &noko_tool_kit::EnvMap) -> noko_plugin_apple_cli::Response {
    noko_plugin_apple_cli::dispatch_legacy(noko_plugin_apple_core::AppleRole::Full, args, env)
}

/// Dispatch using the native adapter supplied by the composition root.
#[must_use]
pub fn dispatch_with_native(
    args: &[String],
    env: &noko_tool_kit::EnvMap,
    native: &dyn noko_plugin_apple_native::NativeCapabilities,
) -> noko_plugin_apple_cli::Response {
    noko_plugin_apple_cli::dispatch_with_native(
        noko_plugin_apple_core::AppleRole::Full,
        args,
        env,
        native,
    )
}

pub mod audiocmd;

/// Dispatch the private audio commands using injected host capabilities.
#[must_use]
pub fn dispatch_hidden_audio(
    args: &[String],
    env: &noko_tool_kit::EnvMap,
    deps: &mut dyn audiocmd::AudioSessionDeps,
) -> Option<noko_plugin_apple_cli::Response> {
    audiocmd::dispatch(args, env, deps)
}

pub use noko_plugin_apple_cli::{environment_for_args, error, protect_response};

#[must_use]
pub fn preflight(
    args: &[String],
    env: &noko_tool_kit::EnvMap,
) -> Option<noko_plugin_apple_cli::Response> {
    noko_plugin_apple_cli::preflight(noko_plugin_apple_core::AppleRole::Full, args, env)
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
    let mut audio = UnavailableAudio;
    dispatch_with_deps_and_audio(args, env, deps, &mut audio)
}

/// Dispatch with explicitly supplied audio capabilities.
#[must_use]
pub fn dispatch_with_deps_and_audio(
    args: &[String],
    env: &noko_tool_kit::EnvMap,
    deps: read::AppleDeps,
    audio: &mut dyn audiocmd::AudioSessionDeps,
) -> noko_plugin_apple_cli::Response {
    if let Some(response) = dispatch_hidden_audio(args, env, audio) {
        return response;
    }
    use noko_plugin_apple_gql::{OperationKind, ResolverRegistry};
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
    let secrets = vec![deps.config.storage.download_secret.clone()];
    let progress = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
    let progress_sink = progress.clone();
    let registry = match noko_plugin_apple_write::FullRegistry::with_progress_sink(
        deps,
        std::sync::Arc::new(move |event| {
            let message = format!("{:?}: {}", event.kind, event.domain.0);
            let safe = scrub_progress(&message, &secrets);
            if let Ok(mut pending) = progress_sink.lock() {
                pending.push(safe);
            }
        }),
    ) {
        Ok(registry) => registry,
        Err(err) => return noko_plugin_apple_cli::error(err, false),
    };
    let mut clean = Vec::new();
    let mut iter = args.iter();
    let mut pretty = false;
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "--" => {
                clean.extend(iter.map(String::as_str));
                break;
            }
            "--pretty" => pretty = true,
            "--config" => {
                let _ = iter.next();
            }
            "--version" | "--help" | "-h" => {
                return noko_plugin_apple_cli::dispatch(
                    noko_plugin_apple_core::AppleRole::Full,
                    args,
                    env,
                    native.as_ref(),
                    &registry,
                );
            }
            _ => clean.push(arg.as_str()),
        }
    }
    if let ["permissions", "request", domain] = clean.as_slice() {
        let mut map = serde_json::Map::new();
        map.insert("domains".into(), serde_json::json!([domain]));
        let response = match registry.resolve(OperationKind::Mutation, "requestPermissions", map) {
            Ok(value) => noko_plugin_apple_cli::success(value, pretty),
            Err(err) => noko_plugin_apple_cli::error(err, pretty),
        };
        return emit_progress(response, &progress);
    }
    let response = noko_plugin_apple_cli::dispatch(
        noko_plugin_apple_core::AppleRole::Full,
        args,
        env,
        native.as_ref(),
        &registry,
    );
    emit_progress(response, &progress)
}

fn scrub_progress(
    message: &str,
    secrets: &[String],
) -> Result<String, noko_plugin_apple_core::EncodeSecretError> {
    let encoded = noko_plugin_apple_core::Encoder::new(false)
        .encode_with_secrets(serde_json::json!(message), secrets)?;
    Ok(serde_json::from_str(&encoded)?)
}

fn emit_progress(
    response: noko_plugin_apple_cli::Response,
    progress: &std::sync::Mutex<Vec<Result<String, noko_plugin_apple_core::EncodeSecretError>>>,
) -> noko_plugin_apple_cli::Response {
    let Ok(pending) = progress.lock() else {
        return redaction_failure();
    };
    if pending.iter().any(Result::is_err) {
        return redaction_failure();
    }
    for message in pending.iter().flatten() {
        eprintln!("{message}");
    }
    response
}

fn redaction_failure() -> noko_plugin_apple_cli::Response {
    noko_plugin_apple_cli::Response {
        output: r#"{"error":"REDACTION_FAILURE"}"#.into(),
        exit_code: 2,
    }
}

struct UnavailableAudio;
impl audiocmd::AudioSessionDeps for UnavailableAudio {
    fn devices(
        &mut self,
    ) -> Result<Vec<noko_plugin_apple_native::AudioDeviceDto>, noko_plugin_apple_core::AppleError>
    {
        Err(noko_plugin_apple_core::AppleError::PlatformUnavailable)
    }
    fn capture(&mut self) -> Result<Option<Vec<f32>>, noko_plugin_apple_core::AppleError> {
        Err(noko_plugin_apple_core::AppleError::PlatformUnavailable)
    }
    fn playback(
        &mut self,
        _: &noko_plugin_apple_native::AudioDeviceDto,
        _: &[f32],
    ) -> Result<(), noko_plugin_apple_core::AppleError> {
        Err(noko_plugin_apple_core::AppleError::PlatformUnavailable)
    }
    fn now(&self) -> std::time::Duration {
        std::time::Duration::ZERO
    }
    fn stopped(&self) -> bool {
        true
    }
}

#[cfg(test)]
mod progress_tests {
    use super::*;

    #[test]
    fn progress_scrubs_configured_secrets_and_fails_closed_on_marker_collision() {
        let secret = "synthetic-secret".to_owned();
        let message = format!("Requesting: prefix-{secret}-suffix");
        let safe = scrub_progress(&message, &[secret]).unwrap();
        assert_eq!(safe, "Requesting: prefix-[REDACTED]-suffix");
        let failure = scrub_progress("Requesting: REDACTED", &["REDACTED".into()]);
        assert!(matches!(
            failure,
            Err(noko_plugin_apple_core::EncodeSecretError::Redaction(_))
        ));
        let response = emit_progress(
            noko_plugin_apple_cli::Response {
                output: "sensitive".into(),
                exit_code: 0,
            },
            &std::sync::Mutex::new(vec![failure]),
        );
        assert_eq!(response.exit_code, 2);
        assert!(!response.output.contains("sensitive"));
    }
}
