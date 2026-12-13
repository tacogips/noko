#![forbid(unsafe_code)]
//! Local task, knowledge, and search store composition.
use std::path::PathBuf;

use noko_tasks::{
    SqliteTaskStore, TaskStore, TopicConfig, TopicId, TopicKind, TopicSandboxCeiling,
};

use super::Composition;

/// Paths of the local durable stores.
#[derive(Clone, Debug)]
pub struct StorePaths {
    pub tasks: PathBuf,
    pub knowledge: PathBuf,
    pub attachments: PathBuf,
    pub search_index: PathBuf,
    pub memory: PathBuf,
    app_root: PathBuf,
}

impl From<&Composition> for StorePaths {
    fn from(composition: &Composition) -> Self {
        let app_root = composition.app_root.clone();
        Self {
            tasks: app_root.join("tasks/tasks.sqlite"),
            knowledge: app_root.join("knowledge/knowledge.sqlite"),
            attachments: app_root.join("knowledge/attachments"),
            search_index: app_root.join("search-index"),
            memory: app_root.join("memory"),
            app_root,
        }
    }
}

impl StorePaths {
    fn ensure_dirs(&self) -> Result<(), noko_fsafe::FsafeError> {
        for dir in [
            self.app_root.as_path(),
            self.tasks
                .parent()
                .ok_or(noko_fsafe::FsafeError::InvalidPath)?,
            self.knowledge
                .parent()
                .ok_or(noko_fsafe::FsafeError::InvalidPath)?,
            self.attachments.as_path(),
            self.search_index.as_path(),
        ] {
            noko_fsafe::ensure_private_dir(dir, &Default::default())?;
        }
        Ok(())
    }
}

/// Open the task store and initialize its general topic.
pub fn open_tasks(
    composition: &Composition,
) -> Result<SqliteTaskStore, Box<dyn std::error::Error>> {
    let paths = StorePaths::from(composition);
    paths.ensure_dirs()?;
    let store = SqliteTaskStore::open(&paths.tasks, composition.clock())?;
    let id = TopicId::new("topic:general")?;
    if store.get_topic(&id)?.is_none() {
        let config = TopicConfig {
            id: id.clone(),
            kind: TopicKind::General,
            memory_id: "topic-general".into(),
            delegatable_tags: Vec::new(),
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: Vec::new(),
            autonomous_pool: None,
        };
        if let Err(error) = store.create_topic(config)
            && store.get_topic(&id)?.is_none()
        {
            return Err(error.into());
        }
    }
    Ok(store)
}

/// Open the knowledge store with captured environment values registered for redaction.
pub fn open_knowledge(
    composition: &Composition,
) -> Result<noko_knowledge::SqliteKnowledgeStore, Box<dyn std::error::Error>> {
    let paths = StorePaths::from(composition);
    paths.ensure_dirs()?;
    let root = noko_fsafe::Root::open(
        paths
            .knowledge
            .parent()
            .ok_or(noko_fsafe::FsafeError::InvalidPath)?,
        true,
        None,
    )?;
    Ok(noko_knowledge::SqliteKnowledgeStore::open(
        &paths.knowledge,
        root,
        composition.redactor(),
        composition.clock(),
    )?)
}

/// Open the local search index.
pub fn open_search(
    composition: &Composition,
) -> Result<noko_search::SearchIndex, Box<dyn std::error::Error>> {
    let paths = StorePaths::from(composition);
    paths.ensure_dirs()?;
    Ok(noko_search::SearchIndex::open(&paths.app_root)?)
}

/// Return all configured topic identifiers and the topicless scope for the local owner.
pub fn local_owner_scope(tasks: &dyn TaskStore) -> Result<Vec<String>, noko_tasks::TaskError> {
    let mut topics: Vec<String> = tasks
        .list_topics()?
        .into_iter()
        .map(|topic| topic.id.to_string())
        .collect();
    if !topics.iter().any(|topic| topic == "topic:general") {
        topics.push("topic:general".into());
    }
    topics.push(noko_search::schema::LOCAL_OWNER_SCOPE.into());
    topics.sort();
    topics.dedup();
    Ok(topics)
}

/// Synchronize incremental changes from the stores into the search index.
pub fn sync_index(
    index: &mut noko_search::SearchIndex,
    tasks: &dyn TaskStore,
    knowledge: &dyn noko_knowledge::KnowledgeStore,
) -> noko_search::Result<()> {
    index.index_from_stores(tasks, knowledge, &[]).map(|_| ())
}

/// Return the local owner's memory root without creating it.
pub fn local_memory_root(composition: &Composition) -> PathBuf {
    StorePaths::from(composition).memory
}

/// Index changes from all local owner stores.
pub fn index_local_stores(
    index: &mut noko_search::SearchIndex,
    tasks: &dyn TaskStore,
    knowledge: &dyn noko_knowledge::KnowledgeStore,
    memory: &noko_memory::store::MemoryStore<'_>,
) -> noko_search::Result<noko_search::IndexReport> {
    index.index_from_stores(tasks, knowledge, &[memory])
}

/// Rebuild the local index directly, without opening the old index first.
pub fn reindex_local_stores(
    composition: &Composition,
    tasks: &dyn TaskStore,
    knowledge: &dyn noko_knowledge::KnowledgeStore,
    memory: &noko_memory::store::MemoryStore<'_>,
    options: noko_search::ReindexOptions,
) -> Result<noko_search::IndexReport, Box<dyn std::error::Error>> {
    let (_, report) = noko_search::SearchIndex::reindex_stores_at(
        &composition.app_root,
        tasks,
        knowledge,
        &[memory],
        options,
    )?;
    Ok(report)
}

/// Inspect search status without creating any store directories.
pub fn inspect_search_status(
    composition: &Composition,
) -> noko_search::Result<noko_search::SearchStatus> {
    noko_search::SearchIndex::inspect_status(&composition.app_root)
}
