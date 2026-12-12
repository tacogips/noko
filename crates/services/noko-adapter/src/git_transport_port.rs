//! Runner-bound adapter for the supervised Git transport host.
use crate::{
    git_transport,
    git_transport_host::{GitTransportHost, GitTransportIntent, VerifiedTransportRepositoryGrant},
    workflow_plugin::owned::GitTransportPort,
};
use noko_gitexec::TransportBinding;
use noko_session::{
    AdapterError, AdapterFuture, GitAttemptRecord, GitDisposition, GitFinalizeOutcome, GitRoute,
    PluginAuthoredContext, PluginDispatchContext, PluginExecutionRequest,
};
use ring::digest::{Context, SHA256};
use std::sync::Arc;

/// Host policy authenticates the exact runner invocation and repository grant.
pub trait GitTransportDispatchAuthority: Send + Sync {
    fn authorize(
        &self,
        request: &PluginExecutionRequest,
        authored: PluginAuthoredContext<'_>,
        context: PluginDispatchContext<'_>,
        record: &GitAttemptRecord,
    ) -> bool;

    /// Re-validate the claim authorized by `authorize` immediately before the
    /// remote mutation starts; a claim fenced since then must not mutate.
    fn recheck_before_mutation(&self, _record: &GitAttemptRecord) -> bool {
        true
    }
}

/// Explicitly provisioned host and pre-admitted repository capability.
pub struct SupervisedGitTransportPort {
    pub host: Arc<GitTransportHost>,
    pub grant: VerifiedTransportRepositoryGrant,
    pub workflow: String,
    pub authority: Arc<dyn GitTransportDispatchAuthority>,
}

fn refusal() -> GitFinalizeOutcome {
    GitFinalizeOutcome {
        output: serde_json::json!({}),
        // Before custody and journal inspection, even this same binding may
        // have an earlier invocation with an uncertain remote effect.
        disposition: GitDisposition::Ambiguous,
    }
}
fn base_digest(
    route: GitRoute,
    authored: PluginAuthoredContext<'_>,
) -> Result<String, AdapterError> {
    let mut config = authored.config.cloned().map(serde_json::Value::Object);
    if let Some(value) = &mut config {
        value.sort_all_objects();
    }
    let config = serde_json::to_vec(&config)
        .map_err(|_| AdapterError("Git transport unavailable".into()))?;
    let version = serde_json::to_vec(&authored.version)
        .map_err(|_| AdapterError("Git transport unavailable".into()))?;
    let mut hash = Context::new(&SHA256);
    for part in [
        route.as_str().as_bytes(),
        version.as_slice(),
        config.as_slice(),
    ] {
        hash.update(&(part.len() as u64).to_be_bytes());
        hash.update(part);
    }
    Ok(hash
        .finish()
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect())
}

impl GitTransportPort for SupervisedGitTransportPort {
    fn capability_digest(&self, base: &str) -> Result<String, AdapterError> {
        self.grant.capability_digest(base)
    }
    fn finalize<'a>(
        &'a self,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: PluginDispatchContext<'a>,
        record: &'a GitAttemptRecord,
    ) -> AdapterFuture<'a, GitFinalizeOutcome> {
        Box::pin(async move {
            let Some(identity) = context.execution_identity else {
                return Ok(refusal());
            };
            let Some(predecessor) = record.commit_predecessor.clone() else {
                return Ok(refusal());
            };
            let b = &record.binding;
            if !matches!(b.route, GitRoute::Push | GitRoute::Publish)
                || b.workflow_id != self.workflow
                || context.workflow_id.as_str() != self.workflow
                || b.step_id != context.step_id.as_str()
                || b.session_id != identity.workflow_execution_id
                || b.execution_id != identity.step_execution_id
                || record.ordinal != identity.attempt.get()
                || record.predecessors != identity.predecessors
                || request.cancel.is_cancelled()
                || !self.authority.authorize(request, authored, context, record)
            {
                return Ok(refusal());
            }
            let Ok(base) = base_digest(b.route, authored) else {
                return Ok(refusal());
            };
            if self.capability_digest(&base).ok().as_deref() != Some(&b.capability_digest) {
                return Ok(refusal());
            }
            let Some(repository) = self.host.repository.to_str() else {
                return Ok(refusal());
            };
            let binding = TransportBinding {
                repository: repository.to_owned(),
                workflow_execution_id: b.session_id.to_string(),
                workflow_id: b.workflow_id.clone(),
                step_id: b.step_id.clone(),
                route: b.route.as_str().into(),
                chain_id: record.chain_id.clone(),
                step_execution_id: b.execution_id.to_string(),
                attempt: record.ordinal,
                capability_digest: b.capability_digest.clone(),
                predecessors: record
                    .predecessors
                    .iter()
                    .map(ToString::to_string)
                    .collect(),
            };
            if !self.authority.recheck_before_mutation(record) {
                return Ok(refusal());
            }
            let intent = GitTransportIntent::for_predecessor(binding, base, self.grant.clone());
            let result = self
                .host
                .finalize_from_predecessor(intent, predecessor, request.cancel.clone())
                .await;
            let Ok(result) = result else {
                // Once the supervised operation starts, an error can follow a remote effect.
                return Ok(GitFinalizeOutcome {
                    output: serde_json::json!({}),
                    disposition: GitDisposition::Ambiguous,
                });
            };
            let output = serde_json::json!({"commitHash": result.result.head, "branch": result.result.branch, "remote": result.result.remote});
            let disposition =
                git_transport::disposition(b.route, &b.execution_id, &record.predecessors, result)
                    .unwrap_or(GitDisposition::Ambiguous);
            let disposition = if matches!(disposition, GitDisposition::NoEffect)
                && (record.ordinal != 1 || !record.predecessors.is_empty())
            {
                GitDisposition::Ambiguous
            } else {
                disposition
            };
            Ok(GitFinalizeOutcome {
                output,
                disposition,
            })
        })
    }
}

#[cfg(test)]
mod ordering_tests {
    use super::*;

    #[test]
    fn transport_base_digest_sorts_nested_config() {
        let config: serde_json::Value =
            serde_json::from_str(r#"{"z":3,"a":{"z":1,"a":2}}"#).unwrap();
        let authored = PluginAuthoredContext {
            version: Some("1"),
            config: config.as_object(),
        };
        assert_eq!(
            base_digest(GitRoute::Push, authored).unwrap(),
            "d9f6157771933430391a1a219cbac194c026dcafd9540909de64779b28893898"
        );
    }
}
