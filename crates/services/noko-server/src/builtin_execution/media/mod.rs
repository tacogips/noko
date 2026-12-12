#![forbid(unsafe_code)]

//! Host-granted HTTP speech synthesis and artifact publication.
#[cfg(unix)]
mod audio_segments;
mod config;
#[cfg(unix)]
pub(in crate::builtin_execution) mod container;
mod custody;
pub use config::MediaToolsConfig;
#[cfg(unix)]
#[allow(dead_code)]
mod ffmpeg;
pub(super) mod local;
#[allow(dead_code)]
mod logic;
#[allow(dead_code)]
mod silence;
#[cfg(unix)]
#[allow(dead_code)]
mod stage;
#[cfg(unix)]
mod tool_probe;
#[cfg(unix)]
pub(super) mod tools;
#[cfg(unix)]
mod video_frames;
pub use custody::MediaArtifactReference;
#[cfg(unix)]
pub(super) use custody::batch::verify_batch_reference;
pub(super) use custody::{Cache, verify_reference};
pub use local::{AppleTtsConfig, CommandTtsConfig};
pub(super) fn grant_credential_fingerprint(value: &str) -> String {
    custody::fingerprint(&json!(value))
}
use noko_adapter::workflow_plugin::BuiltinWorkflow;
use noko_ai_agents::{
    driver::httpturn::HttpxTransport,
    utilities::synthesis::{Provider, SynthesisRequest, synthesize},
};
use noko_clock::Clock;
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use noko_workflow::model::WorkflowId;
use serde::Deserialize;
use serde_json::json;
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

/// A provider endpoint and credential supplied exclusively by the server owner.
#[derive(Clone)]
pub struct MediaProviderGrant {
    pub base_url: String,
    pub credential: Option<String>,
    pub default_model: Option<String>,
    pub models: std::collections::BTreeSet<String>,
}

/// Fixed executable paths supplied by the host, never workflow configuration.
#[derive(Clone)]
pub struct MediaToolGrant {
    pub profile: noko_sandbox::ToolContainerProfile,
    pub host: noko_sandbox::HostPaths,
    pub ffmpeg: PathBuf,
    pub ffprobe: PathBuf,
}

/// Workflow-scoped authority for HTTP synthesis and output custody.
#[derive(Clone)]
pub struct MediaGrant {
    pub output_root: PathBuf,
    /// Maximum size of a host-bound source artifact in bytes.
    pub max_input_bytes: u64,
    pub artifacts: BTreeMap<noko_workflow::model::NodeId, Vec<MediaArtifactReference>>,
    pub providers: BTreeMap<Provider, MediaProviderGrant>,
    pub apple: Option<AppleTtsConfig>,
    pub command: Option<CommandTtsConfig>,
    pub tools: Option<MediaToolGrant>,
    pub default_provider: Option<Provider>,
    pub timeout: Duration,
}
fn media_runtime_allowed(
    host: noko_sandbox::HostOs,
    runtime: noko_sandbox::ContainerRuntime,
) -> bool {
    match host {
        noko_sandbox::HostOs::Linux => matches!(
            runtime,
            noko_sandbox::ContainerRuntime::Docker | noko_sandbox::ContainerRuntime::Podman
        ),
        noko_sandbox::HostOs::Macos => runtime == noko_sandbox::ContainerRuntime::AppleContainer,
        _ => false,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum MediaCredentialError {
    InvalidProviderCredential,
}

impl MediaGrant {
    pub(super) fn validate_credentials(&self) -> Result<(), MediaCredentialError> {
        if self.providers.iter().any(|(provider, grant)| {
            if *provider == Provider::Voicevox {
                grant.credential.is_some()
            } else {
                grant.credential.as_ref().is_none_or(String::is_empty)
            }
        }) {
            return Err(MediaCredentialError::InvalidProviderCredential);
        }
        Ok(())
    }

    pub(super) fn valid(&self) -> bool {
        if self.validate_credentials().is_err()
            || self.timeout.is_zero()
            || self.max_input_bytes == 0
            || self.max_input_bytes > 1_000_000_000
            || self.output_root == Path::new("/")
            || self.output_root.canonicalize().ok().as_ref() != Some(&self.output_root)
            || noko_fsafe::Root::open(&self.output_root, true, None).is_err()
            || (self.providers.is_empty()
                && self.apple.is_none()
                && self.command.is_none()
                && self.tools.is_none())
            || self.command.as_ref().is_some_and(|c| !c.valid())
        {
            return false;
        }
        if self.tools.as_ref().is_some_and(|tools| {
            !media_runtime_allowed(noko_sandbox::HostOs::current(), tools.profile.runtime())
        }) {
            return false;
        }
        if self
            .default_provider
            .is_some_and(|p| !self.providers.contains_key(&p))
        {
            return false;
        }
        self.providers.values().all(|grant| {
            let Ok(url) = url::Url::parse(&grant.base_url) else {
                return false;
            };
            let loopback = url.host_str().is_some_and(|host| {
                host == "localhost"
                    || host
                        .parse::<std::net::IpAddr>()
                        .is_ok_and(|ip| ip.is_loopback())
            });
            (url.scheme() == "https" || (url.scheme() == "http" && loopback))
                && url.username().is_empty()
                && url.password().is_none()
                && url.query().is_none()
                && url.fragment().is_none()
                && url.host_str().is_some()
                && grant
                    .default_model
                    .as_ref()
                    .is_none_or(|m| grant.models.contains(m))
        })
    }
}

pub(super) struct MediaHost {
    pub workflow_id: WorkflowId,
    pub grant: MediaGrant,
    pub pinned_root: Arc<noko_fsafe::Root>,
    pub cache: Arc<Cache>,
    pub grant_identity: serde_json::Value,
    pub clock: Arc<dyn Clock>,
    pub fallback: Arc<dyn BuiltinWorkflow>,
    pub local: Option<local::Ports>,
    #[cfg(unix)]
    pub(super) tools: Option<tools::ToolProfile>,
    #[cfg(unix)]
    pub(super) container_runner: Option<Arc<dyn container::MediaContainerRunner>>,
    #[cfg(unix)]
    pub(super) container_lifecycle: Arc<container::ContainerLifecycle>,
}
fn invalid() -> AdapterError {
    AdapterError("invalid or unauthorized text-to-speech request".into())
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Config {
    provider: Option<String>,
    text: String,
    voice: Option<String>,
    model: Option<String>,
    language: Option<String>,
    instructions: Option<String>,
    format: Option<String>,
    speaker: Option<u32>,
    max_attempts: Option<u8>,
    timeout_ms: Option<u64>,
    not_after: Option<String>,
}
fn expired_request(
    value: Option<&str>,
    now: chrono::DateTime<chrono::Utc>,
) -> Result<bool, AdapterError> {
    let Some(value) = value.filter(|value| !value.trim().is_empty()) else {
        return Ok(false);
    };
    let deadline = chrono::DateTime::parse_from_rfc3339(value).map_err(|_| invalid())?;
    Ok(now > deadline)
}
#[cfg(test)]
mod expiry_tests {
    use super::expired_request;

    #[test]
    fn media_request_expiry_is_strict_and_validated() {
        let now = chrono::DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
            .unwrap()
            .to_utc();
        assert!(!expired_request(None, now).unwrap());
        assert!(!expired_request(Some(" "), now).unwrap());
        assert!(!expired_request(Some("2026-01-01T00:00:00Z"), now).unwrap());
        assert!(expired_request(Some("2025-12-31T23:59:59Z"), now).unwrap());
        assert!(expired_request(Some("invalid"), now).is_err());
    }
}
impl BuiltinWorkflow for MediaHost {
    fn supports_step_timeout(
        &self,
        id: &WorkflowId,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
    ) -> bool {
        #[cfg(unix)]
        if id == &self.workflow_id
            && matches!(target, noko_workflow::plugin::AuthorizedPluginTarget::BuiltIn { canonical_id } if canonical_id.as_str() == "noko/video-frames")
        {
            return self.tools.is_some() && self.container_runner.is_some();
        }
        self.fallback.supports_step_timeout(id, target)
    }
    fn step_teardown_verified(
        &self,
        id: &WorkflowId,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
    ) -> bool {
        #[cfg(unix)]
        if id == &self.workflow_id
            && matches!(target, noko_workflow::plugin::AuthorizedPluginTarget::BuiltIn { canonical_id } if matches!(canonical_id.as_str(), "noko/video-frames" | "noko/audio-segments"))
        {
            return self.container_lifecycle.teardown_verified();
        }
        self.local
            .as_ref()
            .is_none_or(|p| p.lifecycle.teardown_verified())
            && self.fallback.step_teardown_verified(id, target)
    }
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(invalid()) })
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            #[cfg(unix)]
            if id == "noko/video-frames" {
                if workflow_id != &self.workflow_id {
                    return Err(invalid());
                }
                return self.execute_video(request, authored).await;
            }
            #[cfg(unix)]
            if id == "noko/audio-segments" {
                if workflow_id != &self.workflow_id {
                    return Err(invalid());
                }
                return self.execute_audio_segments(request, authored).await;
            }
            if id != "noko/text-to-speech" {
                return self
                    .fallback
                    .execute_for_workflow(id, request, authored, workflow_id)
                    .await;
            }
            if workflow_id != &self.workflow_id
                || request.cancel.is_cancelled()
                || !request.attachments.is_empty()
                || authored.version.is_some_and(|v| v != "1")
            {
                return Err(invalid());
            }
            let rendered = noko_adapter::workflow_plugin::data::render_config(
                id,
                authored.config.ok_or_else(invalid)?,
                &request.input,
            )
            .map_err(|_| invalid())?;
            let mut config: Config = serde_json::from_value(serde_json::Value::Object(rendered))
                .map_err(|_| invalid())?;
            let expired = expired_request(config.not_after.as_deref(), self.clock.now())?;
            if config.provider.is_none()
                && self.grant.default_provider.is_none()
                && self.grant.providers.is_empty()
                && usize::from(self.grant.apple.is_some())
                    + usize::from(self.grant.command.is_some())
                    == 1
            {
                config.provider = Some(
                    if self.grant.apple.is_some() {
                        "apple"
                    } else {
                        "command"
                    }
                    .into(),
                );
            }
            if matches!(config.provider.as_deref(), Some("apple" | "command")) {
                return self
                    .execute_local(&config, request, workflow_id, expired)
                    .await;
            }
            let provider = match config.provider.as_deref() {
                Some("openai") => Provider::OpenAi,
                Some("elevenlabs") => Provider::ElevenLabs,
                Some("voicevox") => Provider::Voicevox,
                None => self
                    .grant
                    .default_provider
                    .or_else(|| {
                        (self.grant.providers.len() == 1)
                            .then(|| *self.grant.providers.keys().next().unwrap())
                    })
                    .ok_or_else(invalid)?,
                _ => return Err(invalid()),
            };
            let grant = self.grant.providers.get(&provider).ok_or_else(invalid)?;
            let provider_name = match provider {
                Provider::OpenAi => "openai",
                Provider::ElevenLabs => "elevenlabs",
                Provider::Voicevox => "voicevox",
            };
            if config.text.len() > 10_000
                || (provider == Provider::OpenAi && config.text.chars().count() > 4096)
                || (provider == Provider::ElevenLabs && config.text.chars().count() > 5000)
            {
                return Err(invalid());
            }
            if config.voice.as_ref().is_some_and(|s| {
                s.is_empty()
                    || s.len() > 128
                    || !s
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b" _. -".contains(&b))
            }) || config.instructions.as_ref().is_some_and(|s| s.len() > 4096)
                || config.language.as_ref().is_some_and(|s| s.len() > 35)
                || config.speaker.is_some_and(|s| s > 100_000)
            {
                return Err(invalid());
            }
            if (provider == Provider::Voicevox
                && (config.voice.is_some()
                    || config.model.is_some()
                    || config.language.is_some()
                    || config.instructions.is_some()))
                || (provider != Provider::Voicevox && config.speaker.is_some())
                || (provider != Provider::OpenAi && config.instructions.is_some())
                || (provider == Provider::OpenAi && config.language.is_some())
                || (provider == Provider::ElevenLabs && config.voice.is_none())
            {
                return Err(invalid());
            }
            let model = config.model.or_else(|| grant.default_model.clone());
            if model.as_ref().is_some_and(|m| !grant.models.contains(m)) {
                return Err(invalid());
            }
            let format = config.format.unwrap_or_else(|| {
                if provider == Provider::Voicevox {
                    "wav"
                } else {
                    "mp3"
                }
                .into()
            });
            if !match provider {
                Provider::OpenAi => {
                    ["mp3", "opus", "aac", "flac", "wav"].contains(&format.as_str())
                }
                Provider::ElevenLabs => format == "mp3",
                Provider::Voicevox => format == "wav",
            } {
                return Err(invalid());
            }
            let attempts = config.max_attempts.unwrap_or(3);
            if !(1..=8).contains(&attempts) || config.timeout_ms == Some(0) {
                return Err(invalid());
            }
            if config.text.trim().is_empty() || expired {
                let status = if config.text.trim().is_empty() {
                    "skipped"
                } else {
                    "expired"
                };
                return Ok(NodeOutcome {
                    output: json!({"textToSpeech":{"status":status,"provider":provider_name,"path":null,"artifact":null,"played":false,"cached":false}}),
                });
            }
            let timeout = config
                .timeout_ms
                .map(Duration::from_millis)
                .unwrap_or(self.grant.timeout)
                .min(self.grant.timeout);
            let synthesis = SynthesisRequest {
                provider,
                base_url: grant.base_url.clone(),
                credential: grant.credential.clone(),
                text: config.text,
                voice: config.voice,
                model,
                language: config.language,
                instructions: config.instructions,
                format: format.clone(),
                speaker: config.speaker.unwrap_or(1),
                max_attempts: attempts,
                timeout,
            };
            let identity = json!({
                "grant": self.grant_identity,
                "workflow": workflow_id.to_string(), "provider": provider_name,
                "endpoint": synthesis.base_url, "text": synthesis.text,
                "voice": synthesis.voice, "model": synthesis.model,
                "language": synthesis.language, "instructions": synthesis.instructions,
                "format": synthesis.format, "speaker": synthesis.speaker,
                "maxAttempts": synthesis.max_attempts, "timeoutNanos": synthesis.timeout.as_nanos().to_string(),
            });
            if let Some(artifact) = custody::lookup_async(
                self.cache.clone(),
                self.grant.output_root.clone(),
                self.pinned_root.clone(),
                identity.clone(),
            )
            .await
            .map_err(|_| invalid())?
            {
                if request.cancel.is_cancelled() {
                    return Err(invalid());
                }
                return Ok(NodeOutcome {
                    output: json!({"textToSpeech":{
                        "status":"completed", "provider":provider_name, "bytes":artifact.byte_length,
                        "artifact":artifact, "played":false, "cached":true
                    }}),
                });
            }
            let bytes = synthesize(
                &synthesis,
                &HttpxTransport::new(),
                self.clock.as_ref(),
                &request.cancel,
            )
            .await
            .map_err(|_| AdapterError("text-to-speech failed".into()))?;
            if request.cancel.is_cancelled()
                || bytes.is_empty()
                || bytes.len() > 25_000_000
                || !valid_magic(&format, &bytes)
            {
                return Err(invalid());
            }
            let (artifact, cached) = custody::publish_async(
                self.cache.clone(),
                self.grant.output_root.clone(),
                self.pinned_root.clone(),
                identity,
                format,
                bytes,
                request.cancel.clone(),
            )
            .await
            .ok_or_else(invalid)?;
            Ok(NodeOutcome {
                output: json!({"textToSpeech":{"status":"completed","provider":provider_name,"bytes":artifact.byte_length,"artifact":artifact,"played":false,"cached":cached}}),
            })
        })
    }
}
impl MediaHost {
    async fn execute_local(
        &self,
        config: &Config,
        request: &PluginExecutionRequest,
        workflow_id: &WorkflowId,
        expired: bool,
    ) -> Result<NodeOutcome, AdapterError> {
        let name = config.provider.as_deref().ok_or_else(invalid)?;
        let command = match name {
            "apple" if self.grant.apple.is_some() => None,
            "command" => Some(self.grant.command.as_ref().ok_or_else(invalid)?),
            _ => return Err(invalid()),
        };
        let format = command.map_or("wav", |c| c.format.as_str());
        if config.text.len() > 10_000
            || config.text.contains('\0')
            || config.model.is_some()
            || config.language.is_some()
            || config.instructions.is_some()
            || config.speaker.is_some()
            || config.max_attempts.is_some()
            || config.timeout_ms == Some(0)
            || config.format.as_deref().is_some_and(|f| f != format)
            || (command.is_some() && config.voice.is_some())
            || config.voice.as_ref().is_some_and(|v| {
                v.is_empty()
                    || v.len() > 128
                    || !v
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b" _. -".contains(&b))
            })
        {
            return Err(invalid());
        }
        if config.text.trim().is_empty() {
            return Ok(NodeOutcome {
                output: json!({"textToSpeech":{"status":"skipped","provider":name,"artifact":null}}),
            });
        }
        if expired {
            return Ok(NodeOutcome {
                output: json!({"textToSpeech":{"status":"expired","provider":name,"path":null,"artifact":null,"played":false,"cached":false}}),
            });
        }
        let timeout = config
            .timeout_ms
            .map(Duration::from_millis)
            .unwrap_or(self.grant.timeout)
            .min(self.grant.timeout);
        let identity = json!({"grant":self.grant_identity,"workflow":workflow_id.to_string(),"provider":name,"text":config.text,"voice":config.voice,"format":format,"timeoutNanos":timeout.as_nanos().to_string()});
        if let Some(artifact) = custody::lookup_async(
            self.cache.clone(),
            self.grant.output_root.clone(),
            self.pinned_root.clone(),
            identity.clone(),
        )
        .await
        .map_err(|_| invalid())?
        {
            if request.cancel.is_cancelled() {
                return Err(invalid());
            }
            return Ok(NodeOutcome {
                output: json!({"textToSpeech":{"status":"completed","provider":name,"bytes":artifact.byte_length,"artifact":artifact,"played":false,"cached":true}}),
            });
        }
        let bytes = local::synthesize(
            command,
            &config.text,
            config.voice.as_deref(),
            self.pinned_root.clone(),
            self.local.as_ref().ok_or_else(invalid)?,
            timeout,
            &request.cancel,
        )
        .await?;
        if request.cancel.is_cancelled()
            || bytes.is_empty()
            || bytes.len() > 25_000_000
            || !valid_magic(format, &bytes)
        {
            return Err(invalid());
        }
        let (artifact, cached) = custody::publish_async(
            self.cache.clone(),
            self.grant.output_root.clone(),
            self.pinned_root.clone(),
            identity,
            format.into(),
            bytes,
            request.cancel.clone(),
        )
        .await
        .ok_or_else(invalid)?;
        Ok(NodeOutcome {
            output: json!({"textToSpeech":{"status":"completed","provider":name,"bytes":artifact.byte_length,"artifact":artifact,"played":false,"cached":cached}}),
        })
    }
}

fn valid_magic(format: &str, bytes: &[u8]) -> bool {
    match format {
        "wav" => bytes.len() >= 12 && &bytes[..4] == b"RIFF" && &bytes[8..12] == b"WAVE",
        "mp3" => {
            bytes.starts_with(b"ID3")
                || (bytes.len() >= 2 && bytes[0] == 0xff && bytes[1] & 0xe0 == 0xe0)
        }
        "flac" => bytes.starts_with(b"fLaC"),
        "opus" => bytes.starts_with(b"OggS"),
        "aac" => bytes.len() >= 2 && bytes[0] == 0xff && bytes[1] & 0xf6 == 0xf0,
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn grant_rejects_remote_plaintext_and_credentials_in_url() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path().canonicalize().unwrap();
        let mut grant = MediaGrant {
            max_input_bytes: 25_000_000,
            output_root: root,
            artifacts: Default::default(),
            apple: None,
            command: None,
            tools: None,
            providers: [(
                Provider::OpenAi,
                MediaProviderGrant {
                    base_url: "http://example.invalid/v1".into(),
                    credential: Some("synthetic-key".into()),
                    default_model: None,
                    models: Default::default(),
                },
            )]
            .into(),
            default_provider: Some(Provider::OpenAi),
            timeout: Duration::from_secs(1),
        };
        assert!(!grant.valid());
        grant.providers.get_mut(&Provider::OpenAi).unwrap().base_url =
            "https://user:pass@example.invalid/v1".into();
        assert!(!grant.valid());
        grant.providers.get_mut(&Provider::OpenAi).unwrap().base_url =
            "http://127.0.0.1:1234/v1".into();
        assert!(grant.valid());
        grant.max_input_bytes = 0;
        assert!(!grant.valid());
    }
    #[test]
    fn media_tools_fail_closed_on_non_linux() {
        let directory = tempfile::tempdir().unwrap();
        let mut inventory = noko_sandbox::ContainerInventory::default();
        let image = format!("sha256:{}", "a".repeat(64));
        inventory
            .register(
                noko_sandbox::ContainerRuntime::Docker,
                "/usr/bin/runtime".into(),
                [image.clone()],
            )
            .unwrap();
        let profile = noko_sandbox::ToolContainerProfile::new(
            noko_sandbox::ContainerRegistry::default()
                .resolve(
                    &noko_sandbox::ContainerSelection::Concrete(
                        noko_sandbox::ContainerTarget::Runtime {
                            runtime: noko_sandbox::ContainerRuntime::Docker,
                            image: Some(image),
                            runner_path: Some("/usr/bin/runtime".into()),
                        },
                    ),
                    &noko_sandbox::DefaultContainerOverrides::default(),
                    &inventory,
                )
                .unwrap(),
            noko_sandbox::ContainerLimits::default(),
        )
        .unwrap();
        let host = noko_sandbox::HostPaths {
            app_root: directory.path().into(),
            owner_home: directory.path().into(),
            state_dir: directory.path().into(),
        };
        let mut grant = MediaGrant {
            output_root: directory.path().canonicalize().unwrap(),
            max_input_bytes: 1,
            artifacts: Default::default(),
            providers: Default::default(),
            apple: None,
            command: None,
            tools: Some(MediaToolGrant {
                profile,
                host,
                ffmpeg: "/usr/bin/ffmpeg".into(),
                ffprobe: "/usr/bin/ffprobe".into(),
            }),
            default_provider: None,
            timeout: Duration::from_secs(1),
        };
        grant.providers.insert(
            Provider::Voicevox,
            MediaProviderGrant {
                base_url: "http://localhost".into(),
                credential: None,
                default_model: None,
                models: Default::default(),
            },
        );
        assert_eq!(grant.valid(), cfg!(target_os = "linux"));
        grant.tools = None;
        assert!(grant.valid());
    }
    #[test]
    fn template_renders_synthetic_input() {
        let config = serde_json::json!({"text":"{{input.message}}"});
        let rendered = noko_adapter::workflow_plugin::data::render_config(
            "noko/text-to-speech",
            config.as_object().unwrap(),
            &serde_json::json!({"message":"synthetic text"}),
        )
        .unwrap();
        let parsed: Config = serde_json::from_value(serde_json::Value::Object(rendered)).unwrap();
        assert_eq!(parsed.text, "synthetic text");
    }
    #[test]
    fn rejects_incorrect_audio_magic() {
        assert!(!valid_magic("wav", b"{\"error\":true}"));
        assert!(valid_magic("wav", b"RIFF....WAVE"));
        assert!(valid_magic("mp3", b"ID3synthetic"));
        assert!(!valid_magic("flac", b"ID3synthetic"));
    }
}

#[cfg(all(test, unix, not(target_os = "macos")))]
mod grant_validation_tests;

#[cfg(test)]
mod media_runtime_tests {
    use super::media_runtime_allowed;
    use noko_sandbox::{ContainerRuntime, HostOs};

    #[test]
    fn media_tools_on_macos_require_apple_container_profile() {
        assert!(media_runtime_allowed(
            HostOs::Macos,
            ContainerRuntime::AppleContainer
        ));
        assert!(!media_runtime_allowed(
            HostOs::Linux,
            ContainerRuntime::AppleContainer
        ));
        assert!(!media_runtime_allowed(
            HostOs::Other,
            ContainerRuntime::AppleContainer
        ));
    }

    #[test]
    fn media_tools_on_macos_reject_docker_and_podman_machine() {
        for runtime in [ContainerRuntime::Docker, ContainerRuntime::Podman] {
            assert!(!media_runtime_allowed(HostOs::Macos, runtime));
        }
    }
}

#[cfg(all(test, target_os = "macos"))]
mod apple_grant_tests {
    use super::*;
    use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
    use noko_sandbox::{AppleCliConfig, AppleContainerAdmission, MountStagingCustody};
    use std::{future::Future, pin::Pin};
    use tokio_util::sync::CancellationToken;

    struct Runner;
    impl ProcessRunner for Runner {
        fn run<'a>(
            &'a self,
            spec: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            Box::pin(async move {
                let mut result = RunResult::default();
                if spec.args.first().is_some_and(|arg| arg == "--version") {
                    result.stdout = b"container CLI version 9.9.9 (build: release)\n".to_vec();
                }
                Ok(result)
            })
        }
    }

    #[tokio::test]
    async fn media_grant_valid_accepts_bound_apple_profile() {
        use noko_sandbox::{
            ContainerInventory, ContainerRegistry, ContainerRuntime, ContainerSelection,
            ContainerTarget, DefaultContainerOverrides, HostPaths,
        };
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let libexec = root.join("libexec");
        std::fs::create_dir(&libexec).unwrap();
        std::fs::create_dir(libexec.join("container-plugins")).unwrap();
        let cli_path = libexec.join("container");
        std::fs::copy("/usr/bin/true", &cli_path).unwrap();
        let cli = AppleContainerAdmission::verify_cli(
            &AppleCliConfig {
                cli_path: cli_path.clone(),
                allowed_versions: vec!["9.9.9".into()],
                trust_admin_group: true,
            },
            &Runner,
            CancellationToken::new(),
        )
        .await
        .unwrap();
        let app = root.join("app");
        std::fs::create_dir(&app).unwrap();
        let (custody, _) = MountStagingCustody::open(&app, &cli, &Runner, CancellationToken::new())
            .await
            .unwrap();
        let admission = Arc::new(AppleContainerAdmission::new(cli, custody));
        let image = format!("sha256:{}", "a".repeat(64));
        let mut inventory = ContainerInventory::default();
        inventory
            .register(
                ContainerRuntime::AppleContainer,
                cli_path.clone(),
                [image.clone()],
            )
            .unwrap();
        let resolved = ContainerRegistry::default()
            .resolve(
                &ContainerSelection::Concrete(ContainerTarget::Runtime {
                    runtime: ContainerRuntime::AppleContainer,
                    image: Some(image),
                    runner_path: Some(cli_path),
                }),
                &DefaultContainerOverrides::default(),
                &inventory,
            )
            .unwrap();
        let config: MediaToolsConfig = serde_json::from_str(r#"{"container":"media"}"#).unwrap();
        let profile = config
            .profile_with_apple_admission(resolved, admission)
            .unwrap();
        let grant = MediaGrant {
            output_root: root.clone(),
            max_input_bytes: 1,
            artifacts: Default::default(),
            providers: Default::default(),
            apple: None,
            command: None,
            tools: Some(MediaToolGrant {
                profile,
                host: HostPaths {
                    app_root: app,
                    owner_home: root.clone(),
                    state_dir: root,
                },
                ffmpeg: "/usr/bin/ffmpeg".into(),
                ffprobe: "/usr/bin/ffprobe".into(),
            }),
            default_provider: None,
            timeout: Duration::from_secs(1),
        };
        assert!(grant.valid());
    }
}
