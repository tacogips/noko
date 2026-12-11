use crate::TaskError;
use serde::{Deserialize, Serialize};
use std::{path::PathBuf, str::FromStr};
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize)]
pub struct TopicId(String);
impl TopicId {
    pub fn new(value: impl Into<String>) -> Result<Self, TaskError> {
        let value = value.into();
        let slug = value
            .strip_prefix("topic:")
            .ok_or(TaskError::InvalidTopicId)?;
        if slug.is_empty()
            || slug.len() > 63
            || !slug.as_bytes()[0].is_ascii_lowercase() && !slug.as_bytes()[0].is_ascii_digit()
            || !slug
                .bytes()
                .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
        {
            return Err(TaskError::InvalidTopicId);
        }
        Ok(Self(value))
    }
    pub fn as_str(&self) -> &str {
        &self.0
    }
}
impl FromStr for TopicId {
    type Err = TaskError;
    fn from_str(s: &str) -> Result<Self, Self::Err> {
        Self::new(s)
    }
}
impl std::fmt::Display for TopicId {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}
impl<'de> Deserialize<'de> for TopicId {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let s = String::deserialize(d)?;
        Self::new(s).map_err(serde::de::Error::custom)
    }
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum WorkspaceSyncMode {
    PreSyncedCheckout,
    GitRemoteRef,
    GitBundleDelta,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum TopicKind {
    GitRepo {
        root_path: PathBuf,
        default_remote: Option<String>,
        sync_mode: WorkspaceSyncMode,
    },
    Project {
        root_path: Option<PathBuf>,
    },
    General,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum PluginTier {
    Read,
    Write,
    Admin,
}
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct TopicSandboxCeiling {
    pub allowed_executables: Option<Vec<String>>,
    pub denied_executables: Vec<String>,
    pub max_tier: Option<PluginTier>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TopicConfig {
    pub id: TopicId,
    pub kind: TopicKind,
    pub memory_id: String,
    pub delegatable_tags: Vec<String>,
    pub allow_delegate_nodes: Option<Vec<String>>,
    pub sandbox_ceiling: TopicSandboxCeiling,
    pub preferred_workflows: Vec<String>,
    #[serde(
        default,
        rename = "autonomousPool",
        skip_serializing_if = "Option::is_none"
    )]
    pub autonomous_pool: Option<noko_workflow::model::AutonomousPoolConfig>,
}
impl TopicId {
    pub fn parse(value: &str) -> Result<Self, TaskError> {
        Self::new(value)
    }
}
pub(crate) fn create(
    store: &crate::SqliteTaskStore,
    c: TopicConfig,
) -> Result<TopicConfig, TaskError> {
    if let Some(pool) = &c.autonomous_pool {
        pool.validate_non_host()
            .map_err(|e| TaskError::InvalidInput(e.into()))?;
    }
    let expected = format!("topic-{}", &c.id.as_str()[6..]);
    if c.memory_id != expected {
        return Err(TaskError::InvalidInput(
            "memory_id does not match topic id".into(),
        ));
    }
    let now = store.clock.now().to_rfc3339();
    store.lock()?.connection().execute(
        "INSERT INTO topics(topic_id,config_json,created_at,updated_at) VALUES (?1,?2,?3,?3)",
        rusqlite::params![c.id.as_str(), serde_json::to_string(&c)?, now],
    )?;
    Ok(c)
}
pub(crate) fn get(
    store: &crate::SqliteTaskStore,
    id: &TopicId,
) -> Result<Option<TopicConfig>, TaskError> {
    use rusqlite::OptionalExtension;
    let db = store.lock()?;
    let json: Option<String> = db
        .connection()
        .query_row(
            "SELECT config_json FROM topics WHERE topic_id=?1",
            [id.as_str()],
            |r| r.get(0),
        )
        .optional()?;
    json.map(|s| serde_json::from_str(&s).map_err(Into::into))
        .transpose()
}
pub(crate) fn list(store: &crate::SqliteTaskStore) -> Result<Vec<TopicConfig>, TaskError> {
    let db = store.lock()?;
    let mut stmt = db
        .connection()
        .prepare("SELECT config_json FROM topics ORDER BY topic_id")?;
    let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
    let mut result = Vec::new();
    for row in rows {
        result.push(serde_json::from_str(&row?)?);
    }
    Ok(result)
}

/// Read a topic configuration and its revision from the same snapshot.
pub(crate) fn get_versioned(
    store: &crate::SqliteTaskStore,
    id: &TopicId,
) -> Result<Option<(TopicConfig, u64)>, TaskError> {
    use rusqlite::OptionalExtension;
    let db = store.lock()?;
    let row: Option<(String, i64)> = db
        .connection()
        .query_row(
            "SELECT config_json,revision FROM topics WHERE topic_id=?1",
            [id.as_str()],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    row.map(|(json, revision)| {
        Ok((
            serde_json::from_str(&json)?,
            u64::try_from(revision)
                .map_err(|_| TaskError::InvalidInput("invalid topic revision".into()))?,
        ))
    })
    .transpose()
}

pub(crate) fn update(
    store: &crate::SqliteTaskStore,
    config: TopicConfig,
    expected_revision: u64,
) -> Result<TopicConfig, TaskError> {
    use rusqlite::OptionalExtension;
    if let Some(pool) = &config.autonomous_pool {
        pool.validate_non_host()
            .map_err(|e| TaskError::InvalidInput(e.into()))?;
    }
    if config.memory_id != format!("topic-{}", &config.id.as_str()[6..]) {
        return Err(TaskError::InvalidInput(
            "memory_id does not match topic id".into(),
        ));
    }
    let expected_revision =
        i64::try_from(expected_revision).map_err(|_| TaskError::RevisionConflict)?;
    let db = store.lock()?;
    let current: Option<String> = db
        .connection()
        .query_row(
            "SELECT config_json FROM topics WHERE topic_id=?1",
            [config.id.as_str()],
            |row| row.get(0),
        )
        .optional()?;
    let current: TopicConfig = serde_json::from_str(&current.ok_or(TaskError::NotFound)?)?;
    if std::mem::discriminant(&current.kind) != std::mem::discriminant(&config.kind) {
        return Err(TaskError::InvalidInput(
            "topic kind cannot be changed".into(),
        ));
    }
    let changed = db.connection().execute("UPDATE topics SET config_json=?1, revision=revision+1, updated_at=?2 WHERE topic_id=?3 AND revision=?4", rusqlite::params![serde_json::to_string(&config)?, store.clock.now().to_rfc3339(), config.id.as_str(), expected_revision])?;
    if changed == 0 {
        return Err(TaskError::RevisionConflict);
    }
    Ok(config)
}
