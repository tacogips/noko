//! Apply a session-derived change set without storing a separate change set.
//! The admitted source context replaces `--review-session-id`, which is rejected.
//! `--expected-digest` is the new workflow definition revision.
use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::Composition,
};
use noko_cliargs::{Scanner, Token};
use std::{
    collections::{HashMap, HashSet},
    future::Future,
    pin::Pin,
    sync::Arc,
};
use tokio_util::sync::CancellationToken;

struct SelfImprove {
    reference: String,
    values: HashMap<String, String>,
    flags: HashSet<String>,
}

pub(super) fn parse(argv: &[String]) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let mut reference = None;
    let mut values = HashMap::new();
    let mut flags = HashSet::new();
    while let Some(token) = scanner.next_token() {
        match token {
            Token::Positional(value) if reference.is_none() => reference = Some(value),
            Token::LongFlag(flag) if matches!(flag.as_str(), "yes" | "dry-run") => {
                flags.insert(flag);
            }
            Token::LongFlag(flag)
                if matches!(
                    flag.as_str(),
                    "change-set-id"
                        | "expected-digest"
                        | "source-session-id"
                        | "proposal-id"
                        | "review-session-id"
                        | "reason"
                ) =>
            {
                let value = scanner
                    .consume_value(true)
                    .map_err(|error| UsageError(error.to_string()))?;
                values.insert(flag, value);
            }
            _ => return Err(UsageError("invalid self-improve arguments".into())),
        }
    }
    let reference = reference.ok_or_else(|| UsageError("missing workflow reference".into()))?;
    Ok(Box::new(SelfImprove {
        reference,
        values,
        flags,
    }))
}

impl Invocation for SelfImprove {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            use crate::composition::{execution::resolve, session_store::LocalSessionStore};
            use noko_registry::{
                activation::{ActivationStore, OriginId},
                catalog::{Catalog, CatalogSource, WorkflowScope},
                mutable::MutableRegistry,
                service::RegistryService,
            };
            use noko_server::workflow_ops::{
                ApplyHostResources, LocalApplyMode, LocalApplyRequest, apply_local,
                local_apply_plugins,
            };
            use noko_session::SessionId;

            let reference = resolve::classify(&self.reference, None, &ctx.cwd);
            let direct = !matches!(&reference, resolve::WorkflowRef::Registered(_));
            let resolved =
                match resolve::resolve(reference, &ctx.cwd, &ctx.app_root, WorkflowScope::Auto) {
                    Ok(value) => value,
                    Err(error) => {
                        eprintln!("{error}");
                        return ExitStatus::Failure;
                    }
                };
            if direct
                || !resolved.catalog.list().is_ok_and(|entries| {
                    entries.iter().any(|entry| {
                        entry.source == CatalogSource::Mutable
                            && entry.candidate.origin_id == resolved.origin
                            && entry.workflow_id == resolved.id.as_str()
                    })
                })
            {
                eprintln!("unknown workflow");
                return ExitStatus::Failure;
            }
            let usage = |message: &str| {
                eprintln!("{message}");
                ExitStatus::Usage
            };
            let Some(source_id) = self.values.get("source-session-id") else {
                return usage("--source-session-id is required");
            };
            if self.values.contains_key("review-session-id") {
                return usage(
                    "--review-session-id is replaced by the source session's admitted context evidence; omit it",
                );
            }
            let dry = self.flags.contains("dry-run");
            let yes = self.flags.contains("yes");
            if dry && yes {
                return usage("--dry-run cannot be combined with --yes");
            }
            if !dry && !yes {
                return usage("specify --dry-run or --yes");
            }
            let change_set_id = self.values.get("change-set-id").map(String::as_str);
            let expected_digest = self.values.get("expected-digest").map(String::as_str);
            let reason = self.values.get("reason").map(String::as_str);
            if yes
                && (change_set_id.is_none_or(str::is_empty)
                    || expected_digest.is_none_or(str::is_empty)
                    || reason.is_none_or(|v| v.trim().is_empty()))
            {
                return usage(
                    "--yes requires --change-set-id, --expected-digest and a non-blank --reason",
                );
            }
            if expected_digest.is_some_and(|value| {
                value.len() != 64
                    || !value
                        .bytes()
                        .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            }) {
                return usage("--expected-digest must be 64 lowercase hexadecimal characters");
            }
            let session_id = match SessionId::new(source_id.clone()) {
                Ok(id) => id,
                Err(_) => return usage("invalid --source-session-id"),
            };
            let local_store = match LocalSessionStore::open(None, ctx) {
                Ok(store) => store,
                Err(error) => {
                    eprintln!("{error}");
                    return ExitStatus::Failure;
                }
            };
            let home = ctx.app_root.join("workflows");
            let registry = MutableRegistry::with_history_home(
                home.join("temporary-workflows"),
                ctx.app_root.join("tmp"),
                ctx.app_root.clone(),
            );
            let catalog = Arc::new(crate::composition::parents::with_installed_parents(
                Catalog::new(ctx.cwd.clone(), home.clone(), registry.clone()),
                &ctx.app_root,
                &ctx.cwd,
            ));
            let service = Arc::new(RegistryService::with_shared_catalog(
                registry.clone(),
                catalog.clone(),
            ));
            let origin = resolved.origin;
            let workflow = resolved.id;
            let active_origin = origin.clone();
            let active_workflow = workflow.clone();
            let activation = ActivationStore::new(home.join("workflow-state"));
            let principal = crate::composition::session_store::local_session_owner();
            let resources = Arc::new(ApplyHostResources {
                owner: principal.id().to_owned(),
                origin,
                workflow,
                registry,
                service,
                plugins: local_apply_plugins(),
                actions: vec![],
                active: Arc::new(move |id| {
                    id == active_workflow.as_str()
                        && activation
                            .is_active(&OriginId(active_origin.clone()))
                            .unwrap_or(false)
                }),
                excluded: Default::default(),
            });
            let output_source_id = source_id.clone();
            let operator_reason = reason.map(str::to_owned);
            let values = self.values;
            let store = local_store.store;
            let result = tokio::task::spawn_blocking(move || {
                let request = LocalApplyRequest {
                    source_session_id: &session_id,
                    mode: if dry {
                        LocalApplyMode::Propose
                    } else {
                        LocalApplyMode::Apply
                    },
                    change_set_id: values.get("change-set-id").map(String::as_str),
                    expected_digest: values.get("expected-digest").map(String::as_str),
                    proposal_id: values.get("proposal-id").map(String::as_str),
                    reason: values.get("reason").map(String::as_str),
                };
                apply_local(&principal, &resources, &catalog, &store, &request, &cancel)
            })
            .await;
            match result {
                Ok(Ok(outcome)) => {
                    println!(
                        "{}",
                        serde_json::json!({
                            "status": outcome.status, "reason": outcome.reason,
                            "changeSetId": outcome.change_set_id, "expectedDigest": outcome.expected_digest,
                            "baseRevision": outcome.base_revision, "proposalId": outcome.proposal_id,
                            "sourceSessionId": output_source_id, "operatorReason": operator_reason, "replayed": outcome.replayed,
                        })
                    );
                    if matches!(
                        outcome.status.as_str(),
                        "proposed" | "applied" | "noChange" | "unchanged"
                    ) {
                        ExitStatus::Success
                    } else {
                        ExitStatus::Failure
                    }
                }
                Ok(Err(error)) => {
                    eprintln!("{error}");
                    ExitStatus::Failure
                }
                Err(error) => {
                    eprintln!("{error}");
                    ExitStatus::Failure
                }
            }
        })
    }
}
