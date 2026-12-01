//! Workflow-scoped transcription of host-admitted artifacts.
use noko_adapter::workflow_plugin::BuiltinWorkflow;
use noko_ai_agents::{
    core::{EnvMap, Vendor},
    driver::httpturn::HttpxTransport,
    utilities::transcription::{AdmittedTranscriptionRequest, transcribe_admitted},
};
use noko_clock::Clock;
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use noko_workflow::model::WorkflowId;
use serde_json::json;
use std::{
    path::{Component, Path, PathBuf},
    sync::Arc,
    time::Duration,
};

/// A runtime artifact reference carried by the workflow attachment channel.
#[derive(Clone, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SpeechArtifactReference {
    pub file_path: PathBuf,
    pub mime_type: String,
}

/// Projects only artifact references confined to the host-authorized roots.
pub struct SpeechArtifactProjector {
    pub artifact_roots: Vec<PathBuf>,
}
impl noko_session::AttachmentProjector for SpeechArtifactProjector {
    fn project(
        &self,
        attachment: &noko_session::Attachment,
    ) -> Result<noko_session::ProjectedAttachment, noko_session::ProjectionError> {
        let artifact: SpeechArtifactReference = serde_json::from_value(attachment.value.clone())
            .map_err(|_| noko_session::ProjectionError::InvalidAttachment)?;
        let bytes = read_artifact(&self.artifact_roots, &artifact.file_path)
            .map_err(|_| noko_session::ProjectionError::InvalidAttachment)?;
        if bytes.is_empty() || !artifact.mime_type.starts_with("audio/") {
            return Err(noko_session::ProjectionError::InvalidAttachment);
        }
        Ok(noko_session::ProjectedAttachment {
            value: serde_json::to_value(artifact)
                .map_err(|_| noko_session::ProjectionError::InvalidAttachment)?,
        })
    }
}
fn read_artifact(roots: &[PathBuf], path: &Path) -> Result<Vec<u8>, AdapterError> {
    if !path.is_absolute()
        || path.components().any(|part| {
            matches!(
                part,
                Component::ParentDir | Component::CurDir | Component::Prefix(_)
            )
        })
    {
        return Err(invalid());
    }
    let (root, relative) = roots
        .iter()
        .find_map(|root| {
            if !root.is_absolute()
                || root.components().any(|part| {
                    matches!(
                        part,
                        Component::ParentDir | Component::CurDir | Component::Prefix(_)
                    )
                })
            {
                return None;
            }
            path.strip_prefix(root)
                .ok()
                .map(|relative| (root, relative))
        })
        .ok_or_else(invalid)?;
    let root = noko_fsafe::Root::open(root, true, None).map_err(|_| invalid())?;
    root.read_file(relative.to_str().ok_or_else(invalid)?, 25_000_000)
        .map_err(|_| invalid())
}

/// Provider, credential and artifact authority assigned to a single workflow.
#[derive(Clone)]
pub struct SpeechGrant {
    pub vendor: Vendor,
    pub model: Option<String>,
    pub base_url: Option<String>,
    pub credential: String,
    pub timeout: Duration,
    /// Roots authorized for projected workflow artifact attachments.
    pub artifact_roots: Vec<PathBuf>,
    /// Host-supplied artifact references for individual speech nodes.
    pub artifacts:
        std::collections::BTreeMap<noko_workflow::model::NodeId, Vec<SpeechArtifactReference>>,
}
pub(super) fn bounded_grant(grant: &SpeechGrant, ceiling: Duration) -> SpeechGrant {
    let mut bounded = grant.clone();
    bounded.timeout = bounded.timeout.min(ceiling);
    bounded
}
pub(super) struct SpeechHost {
    pub workflow_id: WorkflowId,
    pub grant: SpeechGrant,
    pub media: Option<super::media_projection::MediaArtifactProjector>,
    pub clock: Arc<dyn Clock>,
    pub fallback: Arc<dyn BuiltinWorkflow>,
}
fn invalid() -> AdapterError {
    AdapterError("invalid or unauthorized speech-to-text request".into())
}
impl BuiltinWorkflow for SpeechHost {
    fn supports_step_timeout(
        &self,
        workflow_id: &WorkflowId,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
    ) -> bool {
        self.fallback.supports_step_timeout(workflow_id, target)
    }
    fn step_teardown_verified(
        &self,
        workflow_id: &WorkflowId,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
    ) -> bool {
        self.fallback.step_teardown_verified(workflow_id, target)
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
            if id != "noko/speech-to-text" {
                return self
                    .fallback
                    .execute_for_workflow(id, request, authored, workflow_id)
                    .await;
            }
            if workflow_id != &self.workflow_id
                || request.cancel.is_cancelled()
                || authored.version.is_some_and(|v| v != "1")
            {
                return Err(invalid());
            }
            let config = authored.config.ok_or_else(invalid)?;
            if config.keys().any(|key| key != "attachmentIndex") {
                return Err(invalid());
            }
            let index = match config.get("attachmentIndex") {
                None => 0,
                Some(value) => {
                    usize::try_from(value.as_u64().ok_or_else(invalid)?).map_err(|_| invalid())?
                }
            };
            let attachment = &request.attachments.get(index).ok_or_else(invalid)?.value;
            let media_reference = self.media.as_ref().and_then(|projector| {
                use noko_session::AttachmentProjector;
                projector
                    .project(&noko_session::Attachment {
                        value: attachment.clone(),
                    })
                    .ok()?;
                serde_json::from_value::<super::media::MediaArtifactReference>(attachment.clone())
                    .ok()
            });
            let artifact = if let Some(reference) = &media_reference {
                SpeechArtifactReference {
                    file_path: reference.file_path.clone(),
                    mime_type: reference.mime_type.clone(),
                }
            } else {
                serde_json::from_value(attachment.clone()).map_err(|_| invalid())?
            };
            if self.grant.timeout.is_zero() {
                return Err(invalid());
            }
            let bytes = read_artifact(&self.grant.artifact_roots, &artifact.file_path)?;
            if bytes.is_empty() || request.cancel.is_cancelled() {
                return Err(invalid());
            }
            if let Some(reference) = &media_reference {
                let digest: String = ring::digest::digest(&ring::digest::SHA256, &bytes)
                    .as_ref()
                    .iter()
                    .map(|b| format!("{b:02x}"))
                    .collect();
                if bytes.len() as u64 != reference.byte_length || digest != reference.sha256 {
                    return Err(invalid());
                }
            }
            let mut env = EnvMap::new();
            env.insert("NOKO_SPEECH_KEY".into(), self.grant.credential.clone());
            let transcript = transcribe_admitted(
                AdmittedTranscriptionRequest {
                    vendor: self.grant.vendor,
                    protocol_version: "1.0".into(),
                    timeout: self.grant.timeout,
                    audio: bytes,
                    mime_type: artifact.mime_type,
                    model: self.grant.model.clone(),
                    base_url: self.grant.base_url.clone(),
                    api_key_env: Some("NOKO_SPEECH_KEY".into()),
                    env,
                },
                &HttpxTransport::new(),
                self.clock.as_ref(),
                &request.cancel,
            )
            .await
            .map_err(|_| AdapterError("speech-to-text failed".into()))?;
            if transcript.text.len() > 1_000_000 || request.cancel.is_cancelled() {
                return Err(invalid());
            }
            Ok(NodeOutcome {
                output: json!({"text": transcript.text}),
            })
        })
    }
}
