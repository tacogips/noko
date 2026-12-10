//! Content-addressed workflow bundles and confined publication.
use std::{
    collections::{BTreeMap, BTreeSet},
    io,
    path::Path,
    sync::Mutex,
};

use noko_orchestrator::{caps::WorkflowCaps, launcher::WorkflowCatalogPort, resolver};
use noko_tasks::TopicSandboxCeiling;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::io::AsyncRead;

use crate::{
    framing::{ArtifactHeader, ArtifactPurpose, MeshLimits, recv_artifact},
    rpc::NodeRole,
};

pub(crate) const MIGRATION_SQL: &str = "CREATE TABLE IF NOT EXISTS bundle_cache (digest TEXT NOT NULL, peer TEXT NOT NULL, epoch INTEGER NOT NULL, topic TEXT NOT NULL, task TEXT NOT NULL, attempt INTEGER NOT NULL, PRIMARY KEY (digest, peer, epoch, topic, task, attempt));";

/// Maximum serialized bundle size.
pub const MAX_BUNDLE_BYTES: u64 = 8 * 1024 * 1024;

/// Portable bundle. Payloads are data, never archive paths.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WorkflowBundle {
    pub workflow: Value,
    pub payloads: BTreeMap<String, String>,
}

fn invalid(message: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message.into())
}
fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 128
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
}
// Mesh task IDs contain a slash, so never use them directly as path components.
// The prefix cannot collide with a legacy valid_name component.
fn task_component(task: &str) -> Option<String> {
    if valid_name(task) && task != "." && task != ".." {
        return Some(task.to_owned());
    }
    let id = task.parse::<crate::ids::MeshTaskId>().ok()?;
    if id.to_string() != task {
        return None;
    }
    Some(format!("~{}", digest(task.as_bytes())))
}

#[cfg(test)]
mod task_component_tests {
    use super::task_component;

    #[test]
    fn mesh_task_staging_component_is_confined() {
        let task = format!("main/{}", uuid::Uuid::now_v7());
        let component = task_component(&task).expect("valid mesh task");
        assert!(component.starts_with('~'));
        assert!(!component.contains('/'));
        assert_eq!(task_component("task").as_deref(), Some("task"));
        assert!(task_component("..").is_none());
        assert!(task_component("../escape").is_none());
    }
}
fn canonical(value: Value) -> Value {
    match value {
        Value::Object(map) => Value::Object(
            map.into_iter()
                .map(|(k, v)| (k, canonical(v)))
                .collect::<BTreeMap<_, _>>()
                .into_iter()
                .collect(),
        ),
        Value::Array(values) => Value::Array(values.into_iter().map(canonical).collect()),
        value => value,
    }
}
impl WorkflowBundle {
    /// Serialize in deterministic key order after validating payload names.
    pub fn canonical_bytes(&self) -> io::Result<Vec<u8>> {
        if self.payloads.keys().any(|name| !valid_name(name)) {
            return Err(invalid("invalid payload name"));
        }
        let bytes = serde_json::to_vec(&canonical(
            serde_json::to_value(self).map_err(io::Error::other)?,
        ))
        .map_err(io::Error::other)?;
        if bytes.len() as u64 > MAX_BUNDLE_BYTES {
            return Err(invalid("bundle exceeds size limit"));
        }
        Ok(bytes)
    }
    /// Content address of canonical bytes.
    pub fn digest(&self) -> io::Result<String> {
        Ok(digest(&self.canonical_bytes()?))
    }
}
fn digest(bytes: &[u8]) -> String {
    ring::digest::digest(&ring::digest::SHA256, bytes)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

/// Task identity associated with a transfer.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BundleBinding {
    pub topic: String,
    pub task: String,
    pub attempt: u64,
}
/// Complete authenticated artifact identity, checked again before spawning.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ArtifactBinding {
    pub digest: String,
    pub peer: String,
    pub epoch: u64,
    pub topic: String,
    pub task: String,
    pub attempt: u64,
}

/// Durable published artifact bindings in the mesh database.
pub struct BundleCache {
    db: Mutex<noko_sqlitex::Database>,
}
impl BundleCache {
    /// Open the mesh database under the application root.
    pub fn open(app_root: &Path) -> io::Result<Self> {
        let db = crate::db::open(&app_root.join("mesh/mesh.sqlite"), &noko_clock::SystemClock)
            .map_err(io::Error::other)?;
        Ok(Self { db: Mutex::new(db) })
    }
    fn record(&self, binding: &ArtifactBinding) -> io::Result<()> {
        let epoch = i64::try_from(binding.epoch).map_err(io::Error::other)?;
        let attempt = i64::try_from(binding.attempt).map_err(io::Error::other)?;
        let db = self
            .db
            .lock()
            .map_err(|_| io::Error::other("bundle cache poisoned"))?;
        db.connection().execute(
            "INSERT OR IGNORE INTO bundle_cache (digest,peer,epoch,topic,task,attempt) VALUES (?1,?2,?3,?4,?5,?6)",
            rusqlite::params![binding.digest, binding.peer, epoch, binding.topic, binding.task, attempt],
        ).map_err(io::Error::other)?;
        Ok(())
    }
    /// Check all binding fields, not just the content hash. Database errors fail closed.
    pub fn published_binding_matches(&self, expected: &ArtifactBinding) -> bool {
        let Ok(epoch) = i64::try_from(expected.epoch) else {
            return false;
        };
        let Ok(attempt) = i64::try_from(expected.attempt) else {
            return false;
        };
        let Ok(db) = self.db.lock() else {
            return false;
        };
        db.connection().query_row(
            "SELECT EXISTS(SELECT 1 FROM bundle_cache WHERE digest=?1 AND peer=?2 AND epoch=?3 AND topic=?4 AND task=?5 AND attempt=?6)",
            rusqlite::params![expected.digest, expected.peer, epoch, expected.topic, expected.task, attempt],
            |row| row.get(0),
        ).unwrap_or(false)
    }
    /// Return sorted cached and catalog content addresses.
    pub fn workflows_list(&self, catalog: &dyn WorkflowCatalogPort) -> io::Result<Vec<String>> {
        let db = self
            .db
            .lock()
            .map_err(|_| io::Error::other("bundle cache poisoned"))?;
        let mut statement = db
            .connection()
            .prepare("SELECT DISTINCT digest FROM bundle_cache")
            .map_err(io::Error::other)?;
        let mut digests: BTreeSet<String> = statement
            .query_map([], |row| row.get(0))
            .map_err(io::Error::other)?
            .collect::<Result<_, _>>()
            .map_err(io::Error::other)?;
        digests.extend(catalog.list().into_iter().map(|entry| entry.content_sha256));
        Ok(digests.into_iter().collect())
    }
}

/// Intersect policy ceilings, retaining every denial.
#[must_use]
pub fn effective_sub_policy(
    sub: &TopicSandboxCeiling,
    topic: &TopicSandboxCeiling,
    workflow: &TopicSandboxCeiling,
) -> TopicSandboxCeiling {
    resolver::effective_policy(sub, topic, workflow)
}

fn ensure_dir(root: &noko_fsafe::Root, path: &str) -> io::Result<()> {
    if root.open_dir(path).is_err() {
        let _ = root.mkdir_at(path, 0o700);
    }
    let dir = root.open_dir(path).map_err(io::Error::other)?;
    let info = root.stat_at(path).map_err(io::Error::other)?.info;
    noko_fsafe::check_owner_policy(
        &info,
        &noko_fsafe::OwnerCheck {
            want_dir: true,
            require_single_link: false,
            allowed_perm: Some(0o700),
        },
        noko_fsafe::current_euid(),
    )
    .map_err(io::Error::other)?;
    dir.require_identity().map_err(io::Error::other)
}

/// Receive, validate and publish a bundle under a pinned application root.
/// `epoch_is_current` must consult the live authenticated session binding.
// The two roles are explicit so callers cannot accidentally omit either ingress check.
#[allow(clippy::too_many_arguments)]
pub async fn receive_bundle<R: AsyncRead + Unpin + ?Sized>(
    reader: &mut R,
    app_root: &Path,
    header: &ArtifactHeader,
    binding: ArtifactBinding,
    sender: NodeRole,
    receiver: NodeRole,
    epoch_is_current: impl Fn() -> bool,
    cache: &BundleCache,
) -> io::Result<WorkflowCaps> {
    receive_bundle_inner(
        reader,
        app_root,
        header,
        binding,
        sender,
        receiver,
        epoch_is_current,
        cache,
        None,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn receive_bundle_inner<R: AsyncRead + Unpin + ?Sized>(
    reader: &mut R,
    app_root: &Path,
    header: &ArtifactHeader,
    binding: ArtifactBinding,
    sender: NodeRole,
    receiver: NodeRole,
    epoch_is_current: impl Fn() -> bool,
    cache: &BundleCache,
    session: Option<(&crate::handshake::HandshakeStore, &str)>,
) -> io::Result<WorkflowCaps> {
    if sender != NodeRole::Main || receiver != NodeRole::Sub || !epoch_is_current() {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "bundle ingress denied",
        ));
    }
    if binding.digest.len() != 64
        || !binding
            .digest
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    {
        return Err(invalid("invalid bundle digest"));
    }
    if header.purpose != ArtifactPurpose::Bundle
        || header.sha256 != binding.digest
        || header.task_id != binding.task
        || header.attempt_id != binding.attempt
        || task_component(&binding.task).is_none()
    {
        return Err(invalid("bundle binding mismatch"));
    }
    if header.byte_len > MAX_BUNDLE_BYTES {
        return Err(invalid("bundle exceeds size limit"));
    }
    let task_dir = task_component(&binding.task).ok_or_else(|| invalid("invalid task"))?;
    let root = noko_fsafe::Root::open(app_root, true, None).map_err(io::Error::other)?;
    for path in [
        "mesh".to_owned(),
        "mesh/staging".to_owned(),
        format!("mesh/staging/{task_dir}"),
        format!("mesh/staging/{task_dir}/{}", binding.attempt),
        "mesh/bundles".to_owned(),
    ] {
        ensure_dir(&root, &path)?;
    }
    let staging_dir = format!("mesh/staging/{task_dir}/{}", binding.attempt);
    let staging_root = root.open_dir(&staging_dir).map_err(io::Error::other)?;
    let filename = format!("{}.json", uuid::Uuid::now_v7());
    let staged = format!("{staging_dir}/{filename}");
    struct Cleanup<'a>(&'a noko_fsafe::Root, String);
    impl Drop for Cleanup<'_> {
        fn drop(&mut self) {
            let _ = self.0.remove_file(&self.1);
        }
    }
    let _cleanup = Cleanup(&staging_root, filename.clone());
    recv_artifact(
        reader,
        header,
        &staging_root,
        &filename,
        &MeshLimits::default(),
    )
    .await?;
    let bytes = staging_root
        .read_file(&filename, MAX_BUNDLE_BYTES)
        .map_err(io::Error::other)?;
    let caps = validate_bundle(&bytes)?;
    if !epoch_is_current() {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "stale bundle session",
        ));
    }
    let publish = || {
        root.rename_at(&staged, &format!("mesh/bundles/{}.json", binding.digest))
            .map_err(io::Error::other)
    };
    if let Some((store, bot)) = session {
        store.publish_bundle(&binding, bot, publish)?;
    } else {
        publish()?;
        cache.record(&binding)?;
    }
    Ok(caps)
}

fn validate_bundle(bytes: &[u8]) -> io::Result<WorkflowCaps> {
    let bundle: WorkflowBundle = serde_json::from_slice(bytes).map_err(io::Error::other)?;
    if bundle.canonical_bytes()? != bytes {
        return Err(invalid("bundle is not canonical"));
    }
    let authored = noko_workflow::validate::validate_authored_bytes(
        &serde_json::to_vec(&bundle.workflow).map_err(io::Error::other)?,
    )
    .map_err(|e| invalid(format!("invalid workflow: {e:?}")))?;
    let definition = noko_workflow::model::WorkflowDefinition::materialize(authored)
        .map_err(|e| invalid(format!("invalid workflow: {e}")))?;
    let catalog = noko_workflow::validate::PluginCatalog::default();
    let context = noko_workflow::validate::ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    noko_workflow::validate::DefaultValidator
        .validate(definition, &context)
        .map_err(|e| invalid(format!("invalid workflow: {e:?}")))?;
    let caps = resolver::derive_caps(&bundle.workflow);
    Ok(caps)
}

/// Per-connection snapshot of remote bundle addresses.
pub struct RemoteBundles {
    epoch: u64,
    digests: tokio::sync::Mutex<Option<BTreeSet<String>>>,
}
impl RemoteBundles {
    /// Create a cache for a single authenticated Main session epoch.
    pub fn new(epoch: u64) -> Self {
        Self {
            epoch,
            digests: tokio::sync::Mutex::new(None),
        }
    }
    /// Send a bundle only when the session's workflow list does not contain it.
    pub async fn push_bundle(
        &self,
        conn: &crate::transport::MeshConnection,
        binding: &BundleBinding,
        bundle: &WorkflowBundle,
    ) -> io::Result<bool> {
        let bytes = bundle.canonical_bytes()?;
        let sha256 = digest(&bytes);
        let mut snapshot = self.digests.lock().await;
        if snapshot.is_none() {
            let response = conn
                .request(
                    crate::rpc::WireMethod::NodeWorkflowsList,
                    serde_json::to_value(crate::rpc::WorkflowsListParams { epoch: self.epoch })
                        .map_err(io::Error::other)?,
                )
                .await?;
            let result: crate::rpc::WorkflowsListResult =
                serde_json::from_value(response).map_err(io::Error::other)?;
            *snapshot = Some(result.workflows.into_iter().collect());
        }
        let header = ArtifactHeader {
            purpose: ArtifactPurpose::Bundle,
            task_id: binding.task.clone(),
            attempt_id: binding.attempt,
            sha256: sha256.clone(),
            byte_len: bytes.len() as u64,
            media_type: "application/json".into(),
        };
        let response = conn
            .request(
                crate::rpc::WireMethod::WorkflowBundlePush,
                serde_json::to_value(crate::rpc::BundlePushParams {
                    topic_id: binding.topic.clone(),
                    task_id: binding.task.clone(),
                    attempt_id: binding.attempt,
                    workflow_id: bundle
                        .workflow
                        .get("id")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_owned(),
                    content_sha256: sha256,
                    byte_len: bytes.len() as u64,
                    epoch: self.epoch,
                })
                .map_err(io::Error::other)?,
            )
            .await?;
        let result: crate::rpc::BundlePushResult =
            serde_json::from_value(response).map_err(io::Error::other)?;
        let listed = snapshot
            .as_ref()
            .is_some_and(|digests| digests.contains(&header.sha256));
        if result == crate::rpc::BundlePushResult::AlreadyCached {
            snapshot
                .as_mut()
                .map(|digests| digests.insert(header.sha256));
            return Ok(false);
        }
        if listed {
            return Err(invalid("remote workflow list disagrees with bundle push"));
        }
        let mut stream = conn.open_artifact(&header).await?;
        stream.write_all(&bytes).await?;
        stream.finish().await?;
        if let Some(digests) = snapshot.as_mut() {
            digests.insert(header.sha256);
        }
        Ok(true)
    }
}

fn pending_live(created: std::time::Instant, now: std::time::Instant) -> bool {
    now.saturating_duration_since(created) < std::time::Duration::from_secs(60)
}

#[cfg(test)]
mod pending_expiry_tests {
    #[test]
    fn pending_expires_after_deadline() {
        let created = std::time::Instant::now();
        assert!(super::pending_live(
            created,
            created + std::time::Duration::from_secs(59)
        ));
        assert!(!super::pending_live(
            created,
            created + std::time::Duration::from_secs(60)
        ));
    }
}

type PendingBundle = (
    ArtifactBinding,
    ArtifactHeader,
    String,
    uuid::Uuid,
    std::time::Instant,
);

/// Handler for the two bundle RPCs and their subsequent artifact streams.
pub struct BundleHandler {
    pub app_root: std::path::PathBuf,
    pub store: crate::handshake::HandshakeStore,
    pub catalog: std::sync::Arc<dyn WorkflowCatalogPort>,
    pub cache: std::sync::Arc<BundleCache>,
    pending: Mutex<Vec<PendingBundle>>,
}
impl BundleHandler {
    /// Construct a handler for a Sub node.
    pub fn new(
        app_root: std::path::PathBuf,
        store: crate::handshake::HandshakeStore,
        catalog: std::sync::Arc<dyn WorkflowCatalogPort>,
        cache: std::sync::Arc<BundleCache>,
    ) -> Self {
        Self {
            app_root,
            store,
            catalog,
            cache,
            pending: Mutex::new(Vec::new()),
        }
    }
}
impl crate::transport::InboundHandler for BundleHandler {
    fn handle(
        &self,
        mut ctx: crate::transport::InboundCtx,
    ) -> crate::identity::BoxFuture<'_, Result<Value, crate::rpc::RpcError>> {
        Box::pin(async move {
            let failure = |error: String| crate::rpc::RpcError {
                code: crate::rpc::ErrorCode::InvalidParams.as_i64(),
                message: error,
                data: None,
            };
            let internal = |error: String| crate::rpc::RpcError {
                code: crate::rpc::ErrorCode::InternalError.as_i64(),
                message: error,
                data: None,
            };
            let (peer, bot, epoch) = match ctx.session {
                crate::ingress::ConnPhase::Ready {
                    version: 2,
                    peer_env,
                    peer_bot,
                    peer_epoch,
                } => (peer_env, peer_bot, peer_epoch),
                _ => return Err(failure("session not ready".into())),
            };
            let current = || {
                self.store.binding(&peer).ok().flatten().is_some_and(|b| {
                    b.known_epoch == epoch && b.active_bot.as_deref() == Some(&bot)
                })
            };
            let binding = self
                .store
                .binding(&peer)
                .map_err(|e| internal(e.to_string()))?;
            if !binding
                .is_some_and(|b| b.known_epoch == epoch && b.active_bot.as_deref() == Some(&bot))
            {
                return Err(failure("stale session".into()));
            }
            match ctx.method {
                crate::rpc::WireMethod::NodeWorkflowsList if ctx.artifact.is_none() => {
                    serde_json::to_value(crate::rpc::WorkflowsListResult {
                        workflows: self
                            .cache
                            .workflows_list(self.catalog.as_ref())
                            .map_err(|e| internal(e.to_string()))?,
                    })
                    .map_err(|e| failure(e.to_string()))
                }
                crate::rpc::WireMethod::WorkflowBundlePush if ctx.artifact.is_none() => {
                    let request: crate::rpc::BundlePushParams =
                        serde_json::from_value(ctx.params).map_err(|e| failure(e.to_string()))?;
                    if request.epoch != epoch
                        || request.byte_len > MAX_BUNDLE_BYTES
                        || task_component(&request.task_id).is_none()
                        || request.content_sha256.len() != 64
                        || !request
                            .content_sha256
                            .bytes()
                            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
                    {
                        return Err(failure("invalid bundle request".into()));
                    }
                    let header = ArtifactHeader {
                        purpose: ArtifactPurpose::Bundle,
                        task_id: request.task_id.clone(),
                        attempt_id: request.attempt_id,
                        sha256: request.content_sha256.clone(),
                        byte_len: request.byte_len,
                        media_type: "application/json".into(),
                    };
                    let binding = ArtifactBinding {
                        digest: request.content_sha256,
                        peer: peer.clone(),
                        epoch,
                        topic: request.topic_id,
                        task: request.task_id,
                        attempt: request.attempt_id,
                    };
                    let root = noko_fsafe::Root::open(&self.app_root, true, None)
                        .map_err(|e| internal(e.to_string()))?;
                    let path = format!("mesh/bundles/{}.json", binding.digest);
                    match root.read_file(&path, MAX_BUNDLE_BYTES) {
                        Ok(bytes) => {
                            if bytes.len() as u64 != header.byte_len
                                || digest(&bytes) != binding.digest
                            {
                                return Err(failure("cached bundle digest mismatch".into()));
                            }
                            validate_bundle(&bytes).map_err(|e| failure(e.to_string()))?;
                            self.store
                                .publish_bundle(&binding, &bot, || Ok(()))
                                .map_err(|e| internal(e.to_string()))?;
                            return serde_json::to_value(
                                crate::rpc::BundlePushResult::AlreadyCached,
                            )
                            .map_err(|e| failure(e.to_string()));
                        }
                        Err(noko_fsafe::FsafeError::Io { source, .. })
                            if source.kind() == io::ErrorKind::NotFound => {}
                        Err(error) => return Err(internal(error.to_string())),
                    }
                    let mut pending = self
                        .pending
                        .lock()
                        .map_err(|_| internal("pending requests unavailable".into()))?;
                    // Replacing an identical request permits recovery after a dropped stream.
                    // Expiry and the hard cap bound abandoned requests across sessions.
                    pending.retain(|(old, _, _, _, created)| {
                        pending_live(*created, std::time::Instant::now())
                            && !(old.peer == binding.peer
                                && old.epoch == binding.epoch
                                && old.task == binding.task
                                && old.attempt == binding.attempt)
                    });
                    if pending.len() >= 256 {
                        return Err(failure("excessive bundle requests".into()));
                    }
                    pending.push((
                        binding,
                        header,
                        bot,
                        ctx.connection_id,
                        std::time::Instant::now(),
                    ));
                    serde_json::to_value(crate::rpc::BundlePushResult::Staged)
                        .map_err(|e| failure(e.to_string()))
                }
                crate::rpc::WireMethod::WorkflowBundlePush => {
                    let header: ArtifactHeader =
                        serde_json::from_value(ctx.params).map_err(|e| failure(e.to_string()))?;
                    let binding = {
                        let mut pending = self
                            .pending
                            .lock()
                            .map_err(|_| internal("pending requests unavailable".into()))?;
                        let index = pending
                            .iter()
                            .position(
                                |(binding, expected, expected_bot, connection_id, created)| {
                                    pending_live(*created, std::time::Instant::now())
                                        && binding.peer == peer
                                        && binding.epoch == epoch
                                        && *expected == header
                                        && expected_bot == &bot
                                        && *connection_id == ctx.connection_id
                                },
                            )
                            .ok_or_else(|| failure("unsolicited bundle".into()))?;
                        pending.swap_remove(index).0
                    };
                    let stream = ctx
                        .artifact
                        .as_mut()
                        .ok_or_else(|| failure("missing bundle stream".into()))?;
                    let caps = receive_bundle_inner(
                        stream,
                        &self.app_root,
                        &header,
                        binding,
                        NodeRole::Main,
                        NodeRole::Sub,
                        current,
                        &self.cache,
                        Some((&self.store, &bot)),
                    )
                    .await
                    .map_err(|e| match e.kind() {
                        io::ErrorKind::InvalidData
                        | io::ErrorKind::InvalidInput
                        | io::ErrorKind::PermissionDenied => failure(e.to_string()),
                        _ => internal(e.to_string()),
                    })?;
                    serde_json::to_value(caps).map_err(|e| failure(e.to_string()))
                }
                _ => Err(crate::rpc::RpcError {
                    code: crate::rpc::ErrorCode::MethodNotFound.as_i64(),
                    message: "unsupported method".into(),
                    data: None,
                }),
            }
        })
    }
}
