//! Binds host-granted speech attachments and their projectors.
use super::{ServerBuiltinHost, invalid, media_projection, speech::SpeechArtifactProjector};
use noko_graphql::execution::ExecutionRejection;
use noko_workflow::validate::ValidatedWorkflow;
use std::{collections::BTreeSet, path::Path, sync::Arc};

impl<F, B> ServerBuiltinHost<F, B> {
    pub(super) fn attach_speech(
        &self,
        workflow: &ValidatedWorkflow,
        driver: &mut noko_runner::dispatch::driver::DispatchDriver,
    ) -> Result<(), ExecutionRejection> {
        use noko_runner::dispatch::driver::DispatchNode;
        use noko_workflow::plugin::AuthorizedPluginTarget;
        let id = &workflow.definition.authored().id;
        let grant = self
            .ports
            .grants
            .iter()
            .find(|((_, workflow_id), _)| workflow_id == id)
            .and_then(|(_, grants)| grants.speech.as_ref())
            .ok_or_else(invalid)?;
        let mut bound = BTreeSet::new();
        for step in &workflow.steps {
            if !matches!(&step.plugin_target, Some(AuthorizedPluginTarget::BuiltIn { canonical_id }) if canonical_id.as_str() == "noko/speech-to-text")
            {
                continue;
            }
            if !bound.insert(&step.step.node_id) {
                continue;
            }
            let media_references = self
                .ports
                .grants
                .iter()
                .find(|((_, workflow_id), _)| workflow_id == id)
                .and_then(|(_, grants)| grants.media.as_ref())
                .and_then(|media| media.artifacts.get(&step.step.node_id));
            if grant.artifacts.contains_key(&step.step.node_id) && media_references.is_some() {
                return Err(invalid());
            }
            let references = grant
                .artifacts
                .get(&step.step.node_id)
                .map(|refs| {
                    refs.iter()
                        .map(serde_json::to_value)
                        .collect::<Result<Vec<_>, _>>()
                })
                .or_else(|| {
                    media_references.map(|refs| {
                        refs.iter()
                            .map(serde_json::to_value)
                            .collect::<Result<Vec<_>, _>>()
                    })
                });
            if let Some(references) = references {
                let Some(DispatchNode::Plugin { attachments, .. }) =
                    driver.nodes.get_mut(&step.step.node_id)
                else {
                    return Err(invalid());
                };
                if !attachments.is_empty() {
                    return Err(invalid());
                }
                *attachments = references
                    .map_err(|_| invalid())?
                    .into_iter()
                    .map(|value| noko_session::Attachment { value })
                    .collect();
            }
        }
        Ok(())
    }
    pub(super) fn project_speech(
        &self,
        workflow: &ValidatedWorkflow,
    ) -> Result<Option<Arc<dyn noko_session::AttachmentProjector + Send + Sync>>, ExecutionRejection>
    {
        let id = &workflow.definition.authored().id;
        let mut grants = self
            .ports
            .grants
            .iter()
            .filter(|((_, workflow_id), _)| workflow_id == id);
        let ((origin, _), grants) = grants.next().ok_or_else(invalid)?;
        if self
            .catalog_origins
            .as_ref()
            .and_then(|origins| origins.get(id))
            != Some(origin)
            || grants.speech.is_none()
        {
            return Ok(None);
        }
        if self
            .ports
            .grants
            .keys()
            .filter(|(_, workflow_id)| workflow_id == id)
            .count()
            != 1
        {
            return Err(invalid());
        }
        let grant = grants.speech.as_ref().ok_or_else(invalid)?;
        if grant.timeout.is_zero()
            || self.ports.timeout.is_zero()
            || grant.credential.is_empty()
            || grant.artifact_roots.is_empty()
        {
            return Err(invalid());
        }
        for root in &grant.artifact_roots {
            if root == Path::new("/")
                || root.canonicalize().map_err(|_| invalid())? != *root
                || noko_fsafe::Root::open(root, true, None).is_err()
            {
                return Err(invalid());
            }
        }
        let speech = SpeechArtifactProjector {
            artifact_roots: grant.artifact_roots.clone(),
        };
        if let Some(media) = &grants.media {
            if !media.valid()
                || !grant
                    .artifact_roots
                    .iter()
                    .any(|root| media.output_root.starts_with(root))
            {
                return Err(invalid());
            }
            let references = media
                .artifacts
                .values()
                .flatten()
                .map(serde_json::to_value)
                .collect::<Result<Vec<_>, _>>()
                .map_err(|_| invalid())?;
            return Ok(Some(Arc::new(media_projection::SpeechWithMedia {
                speech,
                media: media_projection::MediaArtifactProjector {
                    root: media.output_root.clone(),
                    max_input_bytes: media.max_input_bytes,
                    pinned_root: Arc::new(
                        noko_fsafe::Root::open(&media.output_root, true, None)
                            .map_err(|_| invalid())?,
                    ),
                    references,
                },
            })));
        }
        Ok(Some(Arc::new(speech)))
    }
}
