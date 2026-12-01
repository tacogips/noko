use noko_session::model::FailureKind;
use noko_workflow::{model::PluginId, plugin::AuthorizedPluginTarget};
use serde_json::Value;

use super::{PluginClaims, WorkerExecutor};

pub(super) fn authorize(
    worker: &WorkerExecutor,
    claims: &PluginClaims<'_>,
) -> Result<AuthorizedPluginTarget, FailureKind> {
    let blocked = || FailureKind::PolicyBlocked;
    let id = PluginId::new(claims.plugin_id).map_err(|_| blocked())?;
    if matches!(
        id.as_str(),
        "noko/git-commit"
            | "noko/git-push"
            | "noko/workflow-create-register-run"
            | "noko/private-workflow"
            | "noko/improve-workflow-context"
            | "noko/improve-workflow-apply"
    ) || !worker.allowed_plugins.contains(&id)
    {
        return Err(blocked());
    }
    let mut candidates = Vec::new();
    if worker.catalog.allowed.contains(&id) {
        candidates.push(AuthorizedPluginTarget::BuiltIn {
            canonical_id: id.clone(),
        });
    }
    for action in worker
        .actions
        .iter()
        .filter(|action| action.enabled && action.canonical_id == id)
    {
        candidates.push(AuthorizedPluginTarget::ManifestAction {
            package_id: action.package_id.clone(),
            action_name: action.action_name.clone(),
            version: action.version.clone(),
            integrity_digest: action.integrity_digest.clone(),
        });
    }
    if candidates.len() != 1 {
        return Err(blocked());
    }
    let target = candidates.pop().ok_or_else(blocked)?;
    if (claims.placed_workflow && claims.preflight_target.is_none())
        || claims
            .preflight_target
            .is_some_and(|claimed| claimed != &target)
    {
        return Err(blocked());
    }
    if claims.version.is_some() || claims.integrity_digest.is_some() {
        match &target {
            AuthorizedPluginTarget::ManifestAction {
                version,
                integrity_digest,
                ..
            } if claims.version.is_none_or(|value| value == version)
                && claims
                    .integrity_digest
                    .is_none_or(|value| value == integrity_digest) => {}
            _ => return Err(blocked()),
        }
    }
    if worker.resolver.is_none() || worker.executor.is_none() {
        return Err(blocked());
    }
    Ok(target)
}

pub(super) fn contains_finalization_token(value: &Value) -> bool {
    match value {
        Value::Object(map) => {
            map.contains_key("runtime_finalization_token")
                || map.values().any(contains_finalization_token)
        }
        Value::Array(values) => values.iter().any(contains_finalization_token),
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_session::contracts::{
        AdapterFuture, NodeOutcome, PluginAction, PluginError, PluginExecutionRequest,
        PluginExecutor, PluginResolver,
    };
    use noko_workflow::plugin::ResolvedPluginAction;
    use std::{path::PathBuf, sync::Arc};

    struct Adapters;
    impl PluginResolver for Adapters {
        fn resolve(&self, target: &AuthorizedPluginTarget) -> Result<PluginAction, PluginError> {
            Ok(PluginAction {
                target: target.clone(),
            })
        }
    }
    impl PluginExecutor for Adapters {
        fn execute<'a>(
            &'a self,
            _: &'a AuthorizedPluginTarget,
            _: &'a PluginExecutionRequest,
        ) -> AdapterFuture<'a, NodeOutcome> {
            Box::pin(async {
                Ok(NodeOutcome {
                    output: Value::Null,
                })
            })
        }
    }
    fn action(id: &str, version: &str) -> ResolvedPluginAction {
        ResolvedPluginAction {
            canonical_id: PluginId::new(id).unwrap(),
            package_id: "pkg".into(),
            action_name: "read".into(),
            version: version.into(),
            integrity_digest: "digest".into(),
            manifest_root: PathBuf::new(),
            entrypoint: PathBuf::new(),
            enabled: true,
        }
    }
    fn claims<'a>(target: Option<&'a AuthorizedPluginTarget>) -> PluginClaims<'a> {
        PluginClaims {
            plugin_id: "pkg/read",
            preflight_target: target,
            version: Some("1"),
            integrity_digest: Some("digest"),
            placed_workflow: true,
        }
    }
    #[test]
    fn selects_canonical_identity_before_job_commitments() {
        let mut worker = WorkerExecutor::default();
        worker
            .allowed_plugins
            .insert(PluginId::new("pkg/read").unwrap());
        worker.resolver = Some(Arc::new(Adapters));
        worker.executor = Some(Arc::new(Adapters));
        let target = AuthorizedPluginTarget::ManifestAction {
            package_id: "pkg".into(),
            action_name: "read".into(),
            version: "1".into(),
            integrity_digest: "digest".into(),
        };
        worker.actions = vec![action("other/write", "1")];
        assert_eq!(
            authorize(&worker, &claims(Some(&target))),
            Err(FailureKind::PolicyBlocked)
        );
        worker.actions = vec![action("pkg/read", "1"), action("pkg/read", "2")];
        assert_eq!(
            authorize(&worker, &claims(Some(&target))),
            Err(FailureKind::PolicyBlocked)
        );
        worker.actions.pop();
        assert_eq!(
            authorize(&worker, &claims(None)),
            Err(FailureKind::PolicyBlocked)
        );
        assert_eq!(authorize(&worker, &claims(Some(&target))), Ok(target));
    }
    #[test]
    fn rejects_missing_adapters_and_preflight_drift() {
        let mut worker = WorkerExecutor::default();
        worker
            .allowed_plugins
            .insert(PluginId::new("pkg/read").unwrap());
        worker.actions.push(action("pkg/read", "1"));
        let target = AuthorizedPluginTarget::ManifestAction {
            package_id: "pkg".into(),
            action_name: "read".into(),
            version: "1".into(),
            integrity_digest: "digest".into(),
        };
        worker.executor = Some(Arc::new(Adapters));
        assert_eq!(
            authorize(&worker, &claims(Some(&target))),
            Err(FailureKind::PolicyBlocked)
        );
        worker.executor = None;
        worker.resolver = Some(Arc::new(Adapters));
        assert_eq!(
            authorize(&worker, &claims(Some(&target))),
            Err(FailureKind::PolicyBlocked)
        );
        worker.executor = Some(Arc::new(Adapters));
        let drift = AuthorizedPluginTarget::ManifestAction {
            package_id: "pkg".into(),
            action_name: "read".into(),
            version: "2".into(),
            integrity_digest: "digest".into(),
        };
        assert_eq!(
            authorize(&worker, &claims(Some(&drift))),
            Err(FailureKind::PolicyBlocked)
        );
    }
    #[test]
    fn normalizes_aliases_and_denies_privileged_aliases() {
        let mut worker = WorkerExecutor::default();
        let id = PluginId::new("noko/read").unwrap();
        worker.allowed_plugins.insert(id.clone());
        worker.catalog.allowed.insert(id.clone());
        worker.resolver = Some(Arc::new(Adapters));
        worker.executor = Some(Arc::new(Adapters));
        let target = AuthorizedPluginTarget::BuiltIn { canonical_id: id };
        for alias in ["vemna/read", "riela/read"] {
            let claim = PluginClaims {
                plugin_id: alias,
                preflight_target: Some(&target),
                version: None,
                integrity_digest: None,
                placed_workflow: true,
            };
            assert_eq!(authorize(&worker, &claim), Ok(target.clone()));
        }
        let denied = PluginId::new("noko/git-push").unwrap();
        worker.allowed_plugins.insert(denied.clone());
        worker.catalog.allowed.insert(denied);
        let claim = PluginClaims {
            plugin_id: "vemna/git-push",
            preflight_target: None,
            version: None,
            integrity_digest: None,
            placed_workflow: false,
        };
        assert_eq!(authorize(&worker, &claim), Err(FailureKind::PolicyBlocked));
    }
    #[test]
    fn workflow_operations_are_denied_even_when_allowlisted() {
        let mut worker = WorkerExecutor {
            resolver: Some(Arc::new(Adapters)),
            executor: Some(Arc::new(Adapters)),
            ..WorkerExecutor::default()
        };
        for id in [
            "noko/private-workflow",
            "noko/workflow-create-register-run",
            "noko/improve-workflow-context",
            "noko/improve-workflow-apply",
        ] {
            let canonical = PluginId::new(id).unwrap();
            worker.allowed_plugins.insert(canonical.clone());
            worker.catalog.allowed.insert(canonical);
            for alias in [id.to_owned(), id.replacen("noko/", "riela/", 1)] {
                let claim = PluginClaims {
                    plugin_id: &alias,
                    preflight_target: None,
                    version: None,
                    integrity_digest: None,
                    placed_workflow: false,
                };
                assert_eq!(authorize(&worker, &claim), Err(FailureKind::PolicyBlocked));
            }
        }
    }
    #[test]
    fn nested_finalization_token_is_rejected() {
        assert!(contains_finalization_token(
            &serde_json::json!({"nested": [{"runtime_finalization_token": "x"}]})
        ));
        assert!(!contains_finalization_token(
            &serde_json::json!({"ordinary": 1})
        ));
    }
}
