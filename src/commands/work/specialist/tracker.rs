//! Tracker delivery through approved reader and writer tools.
use super::transport::{RemoteError, TrackerTransport, WrikeConfig};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, ShutdownProof, SystemProcessRunner};
use noko_specialist::{delivery::OutboxHead, store::SqliteSpecialistStore};
use std::{collections::BTreeSet, future::Future, path::PathBuf, pin::Pin};
use tokio_util::sync::CancellationToken;

const ALLOWED_ENVIRONMENT: &[&str] = &[
    "HOME",
    "WRIKE_GATEWAY_API_CLIENT_ID",
    "WRIKE_GATEWAY_API_CLIENT_SECRET",
    "WRIKE_GATEWAY_ACCESS_TOKEN",
    "WRIKE_GATEWAY_API_BASE_URL",
    "WRIKE_GATEWAY_OAUTH_CALLBACK_PORT",
];

const CREATE: &str =
    "mutation ($input: CreateTaskInput!) { createTask(input: $input) { task { id } } }";
const UPDATE: &str =
    "mutation ($input: UpdateTaskInput!) { updateTask(input: $input) { task { id } } }";
const FIND: &str = "query SpecialistFindReceipt($folderId: ID!, $cursor: String) { tasks(scope: {folderId: $folderId}, page: {pageSize: 100, nextPageToken: $cursor}) { nodes { id description } pageInfo { nextPageToken } } }";

pub(super) struct Tracker<'a> {
    pub config: &'a WrikeConfig,
    pub store: &'a SqliteSpecialistStore<'a>,
    pub directory: Option<PathBuf>,
    pub env: &'a noko_sandbox::EnvMap,
    pub cancel: CancellationToken,
}
impl Tracker<'_> {
    async fn query(
        &self,
        binary: &str,
        document: &str,
        variables: serde_json::Value,
    ) -> Result<serde_json::Value, RemoteError> {
        let path = self
            .directory
            .as_ref()
            .ok_or(RemoteError::Permanent)?
            .join(binary);
        if !path.is_file() {
            return Err(RemoteError::Permanent);
        }
        let mut spec = CommandSpec::new(path);
        spec.args = vec![
            "graphql".into(),
            "query".into(),
            document.into(),
            "--variables".into(),
            variables.to_string(),
        ];
        spec.inherit_env = false;
        spec.env = self
            .env
            .iter()
            .filter(|(k, _)| ALLOWED_ENVIRONMENT.contains(&k.as_str()))
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        spec.stdout_limit = Some(1024 * 1024);
        spec.stderr_limit = Some(64 * 1024);
        spec.output_limit = Some(1024 * 1024);
        spec.deadline = Some(chrono::Utc::now() + chrono::Duration::seconds(30));
        let report = SystemProcessRunner
            .run_with_shutdown(spec, self.cancel.clone())
            .await;
        let result = report
            .result
            .map_err(|error| match (report.shutdown, error) {
                (
                    ShutdownProof::NeverStarted,
                    ProcrunError::InvalidCommand(_)
                    | ProcrunError::Launch(_)
                    | ProcrunError::Unsupported,
                ) => RemoteError::Permanent,
                (ShutdownProof::NeverStarted, ProcrunError::Cancelled) => {
                    RemoteError::Retryable(None)
                }
                _ => RemoteError::Uncertain,
            })?;
        if result.exit_code != 0 || result.signaled || result.truncated {
            return Err(RemoteError::Uncertain);
        }
        let value: serde_json::Value =
            serde_json::from_slice(&result.stdout).map_err(|_| RemoteError::Uncertain)?;
        if value.get("errors").is_some() {
            return Err(RemoteError::Uncertain);
        }
        Ok(value)
    }
    fn mapping(&self, event: &OutboxHead) -> Result<Option<String>, RemoteError> {
        self.store
            .tracker_task(&event.task_id)
            .map_err(|_| RemoteError::Uncertain)
    }
}
impl TrackerTransport for Tracker<'_> {
    fn deliver<'a>(
        &'a self,
        event: &'a OutboxHead,
    ) -> Pin<Box<dyn Future<Output = Result<String, RemoteError>> + Send + 'a>> {
        Box::pin(async move {
            let description = format!(
                "[riela-correlation:{}] {}",
                event.event_id,
                event.payload.chars().take(3000).collect::<String>()
            );
            let (document, key, input) = if event.operation == "ownership" {
                (
                    CREATE,
                    "createTask",
                    serde_json::json!({"folderId":self.config.folder_id,"title":event.payload.chars().take(200).collect::<String>(),"description":description}),
                )
            } else {
                let task = self.mapping(event)?.ok_or(RemoteError::Uncertain)?;
                let payload: serde_json::Value =
                    serde_json::from_str(&event.payload).map_err(|_| RemoteError::Uncertain)?;
                let state = payload
                    .get("state")
                    .and_then(serde_json::Value::as_str)
                    .ok_or(RemoteError::Uncertain)?;
                let key = match state {
                    "succeeded" | "failed" | "cancelled" => state,
                    _ => "active",
                };
                let status = self
                    .config
                    .status_by_lifecycle
                    .get(key)
                    .filter(|v| !v.is_empty())
                    .ok_or(RemoteError::Permanent)?;
                (
                    UPDATE,
                    "updateTask",
                    serde_json::json!({"taskId":task,"status":status,"description":description}),
                )
            };
            let result = self
                .query(
                    "noko-wrike-writer",
                    document,
                    serde_json::json!({"input":input}),
                )
                .await?;
            result
                .pointer(&format!("/data/{key}/task/id"))
                .and_then(serde_json::Value::as_str)
                .filter(|id| !id.is_empty())
                .map(str::to_owned)
                .ok_or(RemoteError::Uncertain)
        })
    }
    fn reconcile<'a>(
        &'a self,
        event: &'a OutboxHead,
    ) -> Pin<Box<dyn Future<Output = Result<Option<String>, RemoteError>> + Send + 'a>> {
        Box::pin(async move {
            let mapped = self.mapping(event)?;
            let marker = format!("[riela-correlation:{}]", event.event_id);
            let mut matches = BTreeSet::new();
            let mut cursors = BTreeSet::new();
            let mut cursor: Option<String> = None;
            for _ in 0..10 {
                let response = self
                    .query(
                        "noko-wrike-reader",
                        FIND,
                        serde_json::json!({"folderId":self.config.folder_id,"cursor":cursor}),
                    )
                    .await?;
                let tasks = response
                    .pointer("/data/tasks/nodes")
                    .and_then(serde_json::Value::as_array)
                    .ok_or(RemoteError::Uncertain)?;
                let page = response
                    .pointer("/data/tasks/pageInfo")
                    .and_then(serde_json::Value::as_object)
                    .ok_or(RemoteError::Uncertain)?;
                for task in tasks {
                    if let (Some(id), Some(description)) = (
                        task.get("id").and_then(serde_json::Value::as_str),
                        task.get("description").and_then(serde_json::Value::as_str),
                    ) && !id.is_empty()
                        && description.contains(&marker)
                    {
                        if mapped.as_deref().is_some_and(|old| old != id) {
                            return Ok(None);
                        }
                        matches.insert(id.to_owned());
                    }
                }
                if matches.len() > 1 {
                    return Ok(None);
                }
                let token = page.get("nextPageToken").ok_or(RemoteError::Uncertain)?;
                if token.is_null() || token.as_str() == Some("") {
                    return Ok(matches.into_iter().next());
                }
                let next = token.as_str().ok_or(RemoteError::Uncertain)?;
                if !cursors.insert(next.to_owned()) {
                    return Ok(None);
                }
                cursor = Some(next.to_owned());
            }
            Ok(None)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    #[tokio::test]
    async fn interrupt_stops_tracker_tool_without_waiting_for_the_deadline() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let tool = dir.path().join("noko-wrike-reader");
        std::fs::write(&tool, "#!/bin/sh\nexec sleep 25\n").unwrap();
        std::fs::set_permissions(&tool, std::fs::Permissions::from_mode(0o700)).unwrap();
        let db_dir = tempfile::tempdir().unwrap();
        std::fs::set_permissions(db_dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let db = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&db_dir.path().canonicalize().unwrap()).unwrap(),
        );
        let store = SqliteSpecialistStore::new(&db);
        let config = WrikeConfig {
            folder_id: "folder".into(),
            status_by_lifecycle: Default::default(),
        };
        let env = noko_sandbox::EnvMap::new();
        let cancel = CancellationToken::new();
        let tracker = Tracker {
            config: &config,
            store: &store,
            directory: Some(dir.path().to_path_buf()),
            env: &env,
            cancel: cancel.clone(),
        };
        let trigger = cancel.clone();
        tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(300)).await;
            trigger.cancel();
        });
        let started = std::time::Instant::now();
        let result = tracker
            .query("noko-wrike-reader", "query { x }", serde_json::json!({}))
            .await;
        assert!(result.is_err());
        assert!(started.elapsed() < std::time::Duration::from_secs(10));
    }
    #[cfg(unix)]
    #[tokio::test]
    async fn never_started_failures_distinguish_launch_and_cancellation() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let tool = dir.path().join("noko-wrike-writer");
        std::fs::write(&tool, "#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(&tool, std::fs::Permissions::from_mode(0o600)).unwrap();
        let db = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&dir.path().canonicalize().unwrap()).unwrap(),
        );
        let store = SqliteSpecialistStore::new(&db);
        let config = WrikeConfig {
            folder_id: "folder".into(),
            status_by_lifecycle: Default::default(),
        };
        let env = noko_sandbox::EnvMap::new();
        let cancel = CancellationToken::new();
        let tracker = Tracker {
            config: &config,
            store: &store,
            directory: Some(dir.path().to_path_buf()),
            env: &env,
            cancel: cancel.clone(),
        };
        assert!(matches!(
            tracker
                .query("noko-wrike-writer", "query", serde_json::json!({}))
                .await,
            Err(RemoteError::Permanent)
        ));
        cancel.cancel();
        assert!(matches!(
            tracker
                .query("noko-wrike-writer", "query", serde_json::json!({}))
                .await,
            Err(RemoteError::Retryable(None))
        ));
    }
}
