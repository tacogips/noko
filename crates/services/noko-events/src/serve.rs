//! Supervised event sources.
use crate::{
    EventDispatcher, EventError, EventRule, sources::registry, supervise::Supervision,
    validate::ValidatedConfig,
};
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

pub struct EventServer;
impl EventServer {
    /// Own an asynchronous runtime environment channel for the server lifetime.
    pub async fn run_with_reader<R: tokio::io::AsyncRead + Unpin>(
        config: ValidatedConfig,
        dispatcher: Arc<dyn EventDispatcher>,
        supervisor: &mut noko_app_core::supervisor::Supervisor,
        cancel: CancellationToken,
        deps: registry::SourceDeps,
        reader: R,
    ) -> Result<(), EventError> {
        let (sender, receiver) = tokio::sync::mpsc::channel(4);
        let forward = crate::runtime_env::forward_frames(reader, sender, cancel.clone());
        let server = Self::run_with_environment(
            config,
            dispatcher,
            supervisor,
            cancel.clone(),
            deps,
            receiver,
        );
        tokio::pin!(forward, server);
        tokio::select! {
            result = &mut server => result,
            result = &mut forward => match result {
                Ok(()) => server.await,
                Err(_) => { cancel.cancel(); let _ = server.await; Err(EventError::Invalid("invalid runtime environment channel".into())) }
            }
        }
    }
    /// P7-20: the supervisor currently requires mutable access to spawn tasks.
    pub async fn run(
        config: ValidatedConfig,
        dispatcher: Arc<dyn EventDispatcher>,
        supervisor: &mut noko_app_core::supervisor::Supervisor,
        cancel: CancellationToken,
        event_plugins: Option<Arc<noko_plugin::launcher::EventPluginHost>>,
    ) -> Result<(), EventError> {
        let deps = registry::SourceDeps {
            event_root: config
                .0
                .event_root
                .clone()
                .ok_or_else(|| EventError::Invalid("event root is required".into()))?,
            receipts: None,
            read_only: config.0.read_only,
            event_plugins,
        };
        Self::run_with_deps(config, dispatcher, supervisor, cancel, deps).await
    }

    pub async fn run_with_deps(
        config: ValidatedConfig,
        dispatcher: Arc<dyn EventDispatcher>,
        supervisor: &mut noko_app_core::supervisor::Supervisor,
        cancel: CancellationToken,
        deps: registry::SourceDeps,
    ) -> Result<(), EventError> {
        let (_sender, receiver) = tokio::sync::mpsc::channel(1);
        Self::run_with_environment(config, dispatcher, supervisor, cancel, deps, receiver).await
    }

    /// Run sources while accepting validated runtime environment generations.
    pub async fn run_with_environment(
        config: ValidatedConfig,
        dispatcher: Arc<dyn EventDispatcher>,
        supervisor: &mut noko_app_core::supervisor::Supervisor,
        cancel: CancellationToken,
        deps: registry::SourceDeps,
        frames: tokio::sync::mpsc::Receiver<crate::runtime_env::EnvironmentFrame>,
    ) -> Result<(), EventError> {
        Self::run_with_baseline_environment(
            config,
            dispatcher,
            supervisor,
            cancel,
            deps,
            frames,
            Default::default(),
        )
        .await
    }

    /// Run sources with an explicitly supplied initial environment and runtime updates.
    pub async fn run_with_baseline_environment(
        config: ValidatedConfig,
        dispatcher: Arc<dyn EventDispatcher>,
        supervisor: &mut noko_app_core::supervisor::Supervisor,
        cancel: CancellationToken,
        deps: registry::SourceDeps,
        mut frames: tokio::sync::mpsc::Receiver<crate::runtime_env::EnvironmentFrame>,
        baseline: std::collections::BTreeMap<String, String>,
    ) -> Result<(), EventError> {
        let initial: std::collections::BTreeMap<String, Option<String>> = baseline
            .into_iter()
            .map(|(name, value)| (name, Some(value)))
            .collect();
        let initial = Arc::new(initial);
        dispatcher.set_environment(&initial);
        let (updates, _) = tokio::sync::watch::channel(Some(initial.clone()));
        let mut sources = Vec::new();
        for spec in &config.0.sources {
            if !spec.paused() {
                match registry::build_with_environment(spec, deps.clone(), Some(initial.clone())) {
                    Ok(source) => sources.push((spec.clone(), source)),
                    Err(error) if matches!(spec, crate::EventSourceSpec::Webhooky { .. }) => {
                        eprintln!("webhooky source unavailable: {error}");
                    }
                    Err(error) => return Err(error),
                }
            }
        }
        for (spec, source) in sources {
            let name = spec.id().to_owned();
            let rules: Vec<EventRule> = config
                .0
                .rules
                .iter()
                .filter(|r| r.source == name)
                .cloned()
                .collect();
            let dispatcher = dispatcher.clone();
            let cancel = cancel.clone();
            let deps = deps.clone();
            let receiver = updates.subscribe();
            let initial = initial.clone();
            supervisor.spawn(
                &name,
                noko_app_core::supervisor::RestartPolicy::Never,
                Arc::new(move || {
                    let build_spec = spec.clone();
                    let build_deps = deps.clone();
                    let supervision = Supervision {
                        spec: spec.clone(),
                        rules: rules.clone(),
                        dispatcher: dispatcher.clone(),
                        cancel: cancel.clone(),
                        updates: receiver.clone(),
                        build: Arc::new(move |values| {
                            registry::build_with_environment(
                                &build_spec,
                                build_deps.clone(),
                                values,
                            )
                        }),
                    };
                    Box::pin(supervision.run(source.clone(), Some(initial.clone())))
                }),
            );
        }
        let mut validator = crate::runtime_env::FrameValidator::default();
        loop {
            tokio::select! {
                () = cancel.cancelled() => break,
                frame = frames.recv() => match frame {
                    Some(frame) => {
                        let frame = match validator.accept(frame) {
                            Ok(frame) => frame,
                            Err(_) => { cancel.cancel(); return Err(EventError::Invalid("invalid runtime environment frame".into())); }
                        };
                        let values = Arc::new(overlay_environment(&initial, &frame.values));
                        dispatcher.set_environment(&values);
                        updates.send_replace(Some(values));
                    }
                    None => { cancel.cancelled().await; break; }
                }
            }
        }
        Ok(())
    }
}

fn overlay_environment(
    baseline: &std::collections::BTreeMap<String, Option<String>>,
    frame: &std::collections::BTreeMap<String, Option<String>>,
) -> std::collections::BTreeMap<String, Option<String>> {
    let mut values = baseline.clone();
    values.extend(frame.clone());
    values
}

pub(crate) fn environment_affects(
    spec: &crate::EventSourceSpec,
    previous: Option<&std::collections::BTreeMap<String, Option<String>>>,
    next: Option<&std::collections::BTreeMap<String, Option<String>>>,
) -> bool {
    let name = match spec {
        crate::EventSourceSpec::Telegram { token_env, .. }
        | crate::EventSourceSpec::Slack { token_env, .. }
        | crate::EventSourceSpec::Discord { token_env, .. }
        | crate::EventSourceSpec::Matrix { token_env, .. } => token_env,
        crate::EventSourceSpec::Webhooky { env, .. } => {
            return env.as_deref().unwrap_or(&[]).iter().any(|name| {
                let value = |map: Option<&std::collections::BTreeMap<String, Option<String>>>| {
                    map.and_then(|map| map.get(name)).cloned().unwrap_or(None)
                };
                value(previous) != value(next)
            });
        }
        _ => return false,
    };
    let value = |map: Option<&std::collections::BTreeMap<String, Option<String>>>| {
        map.and_then(|map| map.get(name)).cloned().unwrap_or(None)
    };
    value(previous) != value(next)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;

    #[test]
    fn runtime_frame_overlays_baseline_and_can_remove_values() {
        let baseline = BTreeMap::from([
            ("TOKEN".into(), Some("initial".into())),
            ("OTHER".into(), Some("keep".into())),
        ]);
        let frame = BTreeMap::from([("TOKEN".into(), None)]);
        let merged = overlay_environment(&baseline, &frame);
        assert_eq!(merged.get("TOKEN"), Some(&None));
        assert_eq!(merged.get("OTHER"), Some(&Some("keep".into())));
    }

    #[test]
    fn environment_updates_only_affect_sources_using_changed_name() {
        let source = crate::EventSourceSpec::Telegram {
            id: "chat".into(),
            base_url: "https://example.invalid".into(),
            token_env: "CHAT_TOKEN".into(),
            cursor_path: "cursor".into(),
            overlap_policy: None,
        };
        let previous = BTreeMap::from([
            ("CHAT_TOKEN".into(), Some("one".into())),
            ("OTHER".into(), Some("a".into())),
        ]);
        let mut next = previous.clone();
        next.insert("OTHER".into(), Some("b".into()));
        assert!(!environment_affects(&source, Some(&previous), Some(&next)));
        next.insert("CHAT_TOKEN".into(), Some("two".into()));
        assert!(environment_affects(&source, Some(&previous), Some(&next)));
    }
    #[test]
    fn webhooky_only_reacts_to_granted_names() {
        let source: crate::EventSourceSpec = serde_json::from_value(serde_json::json!({"kind":"webhooky","id":"relay","fetch_uuid":"id","env":["WEBHOOKY_TEST"]})).unwrap();
        let previous = BTreeMap::from([
            ("WEBHOOKY_TEST".into(), Some("one".into())),
            ("OTHER".into(), Some("one".into())),
        ]);
        let mut next = previous.clone();
        next.insert("OTHER".into(), Some("two".into()));
        assert!(!environment_affects(&source, Some(&previous), Some(&next)));
        next.insert("WEBHOOKY_TEST".into(), None);
        assert!(environment_affects(&source, Some(&previous), Some(&next)));
    }
}
