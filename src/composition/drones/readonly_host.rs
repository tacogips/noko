//! Read-only drone execution for autonomy review and discovery.
use super::{
    LocalDroneLauncher,
    readonly::{self, ReadonlyRole},
};
use crate::composition::Composition;
use noko_orchestrator::{
    discovery::{
        CycleTokenAllowance, DiscoveryError, DiscoveryFinding, DiscoveryHost, FailureClass,
    },
    ids::DroneId,
    launcher::{BoxFuture, DroneEventSink, DroneLauncher},
    receipt::DroneTerminalStatus,
};
use noko_tasks::{TopicId, TopicSandboxCeiling};
use noko_workflow::model::ResolvedAutonomousPool;
use std::{path::PathBuf, sync::Arc};
use tokio_util::sync::CancellationToken;

/// Launches isolated, non-mutating drones for one topic.
pub struct ReadonlyHost {
    context: Composition,
    repository: PathBuf,
    topic: TopicId,
    ceiling: TopicSandboxCeiling,
    pool: ResolvedAutonomousPool,
}
impl ReadonlyHost {
    #[must_use]
    pub fn new(
        context: Composition,
        repository: PathBuf,
        topic: TopicId,
        ceiling: TopicSandboxCeiling,
        pool: ResolvedAutonomousPool,
    ) -> Self {
        Self {
            context,
            repository,
            topic,
            ceiling,
            pool,
        }
    }

    fn context(&self) -> Composition {
        Composition {
            parity_overrides: self.context.parity_overrides.clone(),
            env: self.context.env.clone(),
            home: self.context.home.clone(),
            cwd: self.context.cwd.clone(),
            app_root: self.context.app_root.clone(),
            executable: self.context.executable.clone(),
        }
    }

    /// Execute a read-only review and return the agent's structured output.
    pub async fn review(
        &self,
        prompt: String,
        token_limit: u64,
    ) -> Result<serde_json::Value, String> {
        self.run(ReadonlyRole::Reviewer, prompt, token_limit).await
    }

    async fn run(
        &self,
        role: ReadonlyRole,
        prompt: String,
        token_limit: u64,
    ) -> Result<serde_json::Value, String> {
        let plan = readonly::plan(
            role,
            &self.pool,
            DroneId::new(),
            self.topic.clone(),
            self.repository.clone(),
            self.ceiling.clone(),
            prompt,
        )?;
        let launcher = LocalDroneLauncher::new_with_token_limit(
            self.context(),
            self.repository.clone(),
            None,
            token_limit,
        )
        .map_err(|e| e.to_string())?;
        let (sink, mut events) = DroneEventSink::channel();
        let cancellation = CancellationToken::new();
        let _cancel_on_drop = cancellation.clone().drop_guard();
        let future = launcher.launch(&plan, sink, cancellation);
        tokio::pin!(future);
        let result = loop {
            tokio::select! {
                result = &mut future => break result.map_err(|e| e.to_string())?,
                event = events.recv() => if event.is_none() { return Err("drone event stream closed".into()); },
            }
        };
        if result.terminal != DroneTerminalStatus::Completed {
            return Err("read-only drone failed".into());
        }
        let metadata = std::fs::metadata(&result.output.path).map_err(|e| e.to_string())?;
        if metadata.len() > 1_048_576 {
            return Err("drone output exceeds size limit".into());
        }
        let bytes = std::fs::read(&result.output.path).map_err(|e| e.to_string())?;
        decode_output(&bytes)
    }
}

fn decode_output(bytes: &[u8]) -> Result<serde_json::Value, String> {
    let value: serde_json::Value = serde_json::from_slice(bytes).map_err(|e| e.to_string())?;
    match value.get("text") {
        Some(serde_json::Value::String(text)) => {
            serde_json::from_str(text).map_err(|e| e.to_string())
        }
        _ => Ok(value),
    }
}

fn parse_findings(value: &serde_json::Value) -> Result<Vec<DiscoveryFinding>, DiscoveryError> {
    let findings = value
        .get("findings")
        .and_then(serde_json::Value::as_array)
        .ok_or(DiscoveryError::Invalid("missing discovery findings"))?;
    if findings.len() > 100 {
        return Err(DiscoveryError::Invalid("too many discovery findings"));
    }
    findings
        .iter()
        .map(|finding| {
            let required = |key| {
                finding
                    .get(key)
                    .and_then(serde_json::Value::as_str)
                    .map(str::to_owned)
                    .ok_or(DiscoveryError::Invalid("invalid discovery finding"))
            };
            let failure_class = match required("failure_class")?.as_str() {
                "test_failure" => FailureClass::TestFailure,
                "missing_test" => FailureClass::MissingTest,
                "spec_mismatch" => FailureClass::SpecMismatch,
                "regression" => FailureClass::Regression,
                _ => return Err(DiscoveryError::Invalid("invalid discovery failure class")),
            };
            let spec_ref = match finding.get("spec_ref") {
                None | Some(serde_json::Value::Null) => None,
                Some(value) => Some(
                    value
                        .as_str()
                        .ok_or(DiscoveryError::Invalid("invalid discovery spec reference"))?
                        .to_owned(),
                ),
            };
            Ok(DiscoveryFinding {
                test_id: required("test_id")?,
                spec_ref,
                failure_class,
                redacted_excerpt: required("redacted_excerpt")?,
            })
        })
        .collect()
}
impl DiscoveryHost for ReadonlyHost {
    fn discover<'a>(
        &'a self,
        topic: &'a TopicId,
        allowance: Arc<CycleTokenAllowance>,
    ) -> BoxFuture<'a, Result<Vec<DiscoveryFinding>, DiscoveryError>> {
        Box::pin(async move {
            if *topic != self.topic {
                return Err(DiscoveryError::Invalid("discovery topic mismatch"));
            }
            let limit = allowance.limit();
            if !allowance.try_consume(limit) {
                return Err(DiscoveryError::Invalid("discovery allowance exhausted"));
            }
            let prompt = "Inspect the workspace for missing tests or regressions. Return JSON with a findings array; each finding has test_id, optional spec_ref, failure_class (test_failure, missing_test, spec_mismatch, or regression), and redacted_excerpt.".to_owned();
            let result = self
                .run(ReadonlyRole::Discovery, prompt, limit)
                .await
                .map_err(DiscoveryError::Host)?;
            parse_findings(&result)
        })
    }
    fn stalled_backlog<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<(), DiscoveryError>> {
        Box::pin(async move {
            if *topic != self.topic {
                return Err(DiscoveryError::Invalid("discovery topic mismatch"));
            }
            let context = self.context();
            let topic = topic.clone();
            tokio::task::spawn_blocking(move || {
                use noko_bot::store::BotStore;
                let clock = context.clock();
                let path = context.app_root.join("bot/bot.sqlite");
                let open = || {
                    noko_bot::schema::open(&path, clock.as_ref())
                        .map_err(|error| DiscoveryError::Host(error.to_string()))
                };
                let bots = noko_bot::store::SqliteBotStore::new(open()?, clock.clone());
                let main = bots
                    .get_by_kind(noko_bot::ids::BotKind::Main)
                    .map_err(|error| DiscoveryError::Host(error.to_string()))?
                    .ok_or(DiscoveryError::Invalid("main bot unavailable"))?;
                let epochs = noko_bot::epochs::SqliteEpochStore::new(
                    open()?,
                    clock.clone(),
                    context.redactor(),
                );
                let epoch = epochs
                    .current(main.id)
                    .map_err(|error| DiscoveryError::Host(error.to_string()))?
                    .ok_or(DiscoveryError::Invalid("main bot epoch unavailable"))?;
                let activity = noko_bot::activity::SqliteActivityStore::new(
                    open()?,
                    clock,
                    context.redactor(),
                );
                activity
                    .append(
                        main.id,
                        epoch.epoch,
                        noko_bot::activity::ActivityKind::NeedsYou,
                        &format!("Stalled backlog for topic {topic}"),
                    )
                    .map_err(|error| DiscoveryError::Host(error.to_string()))?;
                Ok(())
            })
            .await?
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn discovery_agent_text_is_decoded_before_validation() {
        let output = serde_json::json!({"text": "{\"findings\":[]}"});
        let decoded = decode_output(&serde_json::to_vec(&output).unwrap()).unwrap();
        assert!(parse_findings(&decoded).unwrap().is_empty());
        assert!(decode_output(br#"{"text":"not json"}"#).is_err());
    }

    #[tokio::test]
    async fn stalled_backlog_records_needs_you_for_the_main_bot() {
        use noko_bot::store::BotStore;
        let root = tempfile::tempdir().unwrap();
        let root = root.path().canonicalize().unwrap();
        let context = Composition {
            parity_overrides: Default::default(),
            env: Default::default(),
            home: root.clone(),
            cwd: root.clone(),
            app_root: root.clone(),
            executable: root.join("noko"),
        };
        let clock = context.clock();
        let path = root.join("bot/bot.sqlite");
        let open = || noko_bot::schema::open(&path, clock.as_ref()).unwrap();
        let bots = noko_bot::store::SqliteBotStore::new(open(), clock.clone());
        let main = bots
            .ensure_bot(noko_bot::ids::BotKind::Main, "main")
            .unwrap();
        let mut epochs =
            noko_bot::epochs::SqliteEpochStore::new(open(), clock.clone(), context.redactor());
        let epoch = epochs
            .rotate(main.id, noko_bot::epochs::EpochReason::Initial, "", "[]")
            .unwrap();
        let topic = TopicId::parse("topic:readonly").unwrap();
        let host = ReadonlyHost::new(
            context,
            root,
            topic.clone(),
            TopicSandboxCeiling::default(),
            noko_workflow::model::resolve_autonomous_pool(None, None, None).unwrap(),
        );
        let other = TopicId::parse("topic:other").unwrap();
        assert!(host.stalled_backlog(&other).await.is_err());
        host.stalled_backlog(&topic).await.unwrap();
        let activity = noko_bot::activity::SqliteActivityStore::new(
            open(),
            clock.clone(),
            noko_redact::Redactor::new(),
        );
        let events = activity
            .read(noko_bot::activity::ActivityQuery {
                bot_id: main.id,
                after_sequence: 0,
                limit: None,
                wait_ms: 0,
            })
            .unwrap();
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].epoch, epoch.epoch);
        assert_eq!(events[0].kind, noko_bot::activity::ActivityKind::NeedsYou);
        assert!(events[0].text.contains(topic.as_str()));
    }

    #[test]
    fn discovery_output_requires_bounded_recognized_findings() {
        let input = serde_json::json!({"findings": [{"test_id": "t", "spec_ref": "s", "failure_class": "missing_test", "redacted_excerpt": "detail"}]});
        let findings = parse_findings(&input).unwrap();
        assert_eq!(findings.len(), 1);
        assert!(matches!(
            findings[0].failure_class,
            FailureClass::MissingTest
        ));
        assert!(parse_findings(&serde_json::json!({"findings": [{"test_id": "t", "failure_class": "unknown", "redacted_excerpt": "detail"}]})).is_err());
        assert!(
            parse_findings(&serde_json::json!({"findings": vec![serde_json::json!({}); 101]}))
                .is_err()
        );
    }
}
