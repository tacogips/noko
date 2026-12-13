#![forbid(unsafe_code)]
//! Durable Tantivy indexing. SQLite remains the source of truth.
use crate::{
    analyzer,
    error::{Result, SearchError},
    schema::{self, SCHEMA_VERSION, SearchSchema},
    watermark::Watermark,
};
use noko_knowledge::{KnowledgeStore, NoteId, TagClass};
use std::path::{Path, PathBuf};
use tantivy::{Index, IndexWriter, TantivyDocument, Term, directory::MmapDirectory, schema::Facet};

/// Heap budget for the per-sync index writer.
const WRITER_HEAP_BYTES: usize = 50_000_000;

/// A complete searchable record supplied by a task adapter.
#[derive(Debug, Clone)]
pub struct SearchDocument {
    pub doc_key: String,
    pub kind: String,
    pub topic: Option<String>,
    pub classes: Vec<String>,
    pub library: Option<String>,
    pub title: String,
    pub body: String,
    pub updated_at: String,
}
/// An ordered task change. A missing document deletes the key.
#[derive(Debug, Clone)]
pub struct TaskChange {
    pub seq: u64,
    pub doc_key: String,
    pub document: Option<SearchDocument>,
}
/// Ordered task changes consumed by the indexer.
pub trait TaskChangeFeed {
    fn changes_since(&self, applied_seq: u64) -> Result<Vec<TaskChange>>;
}
/// Stores to include in an indexing operation.
pub struct SearchSources<'a> {
    pub tasks: &'a dyn TaskChangeFeed,
    pub knowledge: &'a dyn KnowledgeStore,
    pub memories: &'a [&'a noko_memory::store::MemoryStore<'a>],
}

/// Controls the treatment of previously enrolled memory sources.
#[derive(Debug, Clone, Copy, Default)]
pub struct ReindexOptions {
    pub allow_omitted_memory_sources: bool,
}

/// How the active index was opened.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OpenState {
    Existing,
    Initialized,
    Recovered,
}

/// Why an indexing operation rebuilt the index.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RebuildReason {
    Initialized,
    Recovered,
    ExplicitReindex,
}

/// Documents and source cursors committed by an indexing operation.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct IndexReport {
    pub documents_indexed: u64,
    pub documents_deleted: u64,
    pub applied_sequences: std::collections::BTreeMap<String, u64>,
    pub rebuilt: bool,
    pub rebuild_reason: Option<RebuildReason>,
    pub generation: u64,
}
/// Search index under the application root.
pub struct SearchIndex {
    pub(crate) index: Index,
    pub(crate) fields: SearchSchema,
    pub(crate) reader: tantivy::IndexReader,
    pub(crate) _generation_lock: std::fs::File,
    pub(crate) watermark: Watermark,
    pub(crate) path: PathBuf,
    pub(crate) rebuilt: bool,
    pub(crate) analyzer_identity: String,
    pub(crate) active_gen: u64,
    pub(crate) active_dir: String,
    pub(crate) open_state: OpenState,
    pub(crate) text_analyzer: tantivy::tokenizer::TextAnalyzer,
}
impl SearchIndex {
    /// Open or rebuild a missing, corrupt, or incompatible index.
    pub fn open(app_root: &Path) -> Result<Self> {
        Self::open_with_analyzer(app_root, &analyzer::DefaultAnalyzerProvider)
    }
    /// Open using a caller-supplied text analyzer.
    pub fn open_with_analyzer(
        app_root: &Path,
        provider: &dyn analyzer::AnalyzerProvider,
    ) -> Result<Self> {
        Self::open_with_analyzer_and_lock_timeout(
            app_root,
            provider,
            std::time::Duration::from_secs(5),
        )
    }
    /// Open with a bounded lifecycle lock wait.
    pub fn open_with_lock_timeout(app_root: &Path, timeout: std::time::Duration) -> Result<Self> {
        Self::open_with_analyzer_and_lock_timeout(
            app_root,
            &analyzer::DefaultAnalyzerProvider,
            timeout,
        )
    }
    fn open_with_analyzer_and_lock_timeout(
        app_root: &Path,
        provider: &dyn analyzer::AnalyzerProvider,
        timeout: std::time::Duration,
    ) -> Result<Self> {
        let path = app_root.join("search-index");
        noko_fsafe::ensure_private_dir(&path, &noko_fsafe::PrivateDirOptions::default())?;
        let root = noko_fsafe::Root::open(&path, true, None)?;
        if path.join("sync.sqlite").try_exists()?
            && let Ok(Some(index)) = Self::try_open_existing(&root, &path, provider, timeout)
        {
            return Ok(index);
        }
        let (sync_lock, _) = root.open_lock_file("sync.lock", 0o600)?;
        lock_with_deadline(&sync_lock, true, timeout)?;
        let (lifecycle_lock, _) = root.open_lock_file("lifecycle.lock", 0o600)?;
        lock_with_deadline(&lifecycle_lock, true, timeout)?;
        let database_missing = !path.join("sync.sqlite").try_exists()?;
        let prior_generation = path.join("meta.json").try_exists()?
            || root
                .names_at("")?
                .iter()
                .any(|name| name.starts_with("gen-"));
        let mut metadata_lost = crate::generation::enrollment_loss_marker_exists(&path)?
            || (database_missing && prior_generation);
        let mut watermark = match Watermark::open(&path.join("sync.sqlite")) {
            Ok(watermark) => watermark,
            Err(SearchError::Sqlite(rusqlite::Error::SqliteFailure(error, _)))
                if matches!(
                    error.code,
                    rusqlite::ErrorCode::DatabaseCorrupt | rusqlite::ErrorCode::NotADatabase
                ) =>
            {
                metadata_lost = true;
                crate::generation::mark_enrollment_loss(&root)?;
                for name in ["sync.sqlite-wal", "sync.sqlite-shm", "sync.sqlite"] {
                    if path.join(name).try_exists()? {
                        root.remove_file(name)?;
                    }
                }
                root.sync_dir(noko_fsafe::SyncMode::StandardFsync)?;
                Watermark::open(&path.join("sync.sqlite"))?
            }
            Err(error) => return Err(error),
        };
        let previous = watermark.meta()?;
        metadata_lost |=
            prior_generation && previous.is_none() && watermark.all_states()?.is_empty();
        if metadata_lost && previous.is_some() {
            watermark.set_enrollment_unverified(true)?;
        }
        let (expected, fields) = SearchSchema::build();
        let compatible = ["tasks", "knowledge"].into_iter().all(|source|
            matches!(watermark.get(source), Ok(Some((_, version, identity))) if version == SCHEMA_VERSION && identity == provider.identity()));
        let opened = if compatible {
            if let Some((_, ref dir, _)) = previous {
                crate::generation::validate_gen_dir_name(dir)?;
                MmapDirectory::open(path.join(dir))
                    .ok()
                    .and_then(|d| Index::open(d).ok())
                    .filter(|index| index.schema() == expected && index.reader().is_ok())
            } else {
                None
            }
        } else {
            None
        };
        let text_analyzer = provider.analyzer();
        let (index, active_gen, active_dir, open_state) = if let Some(index) = opened {
            let (generation, directory, _) =
                previous.ok_or(SearchError::Invalid("missing generation"))?;
            (index, generation, directory, OpenState::Existing)
        } else {
            let was_initialized =
                metadata_lost || previous.is_some() || path.join("meta.json").try_exists()?;
            let next_gen = previous.as_ref().map_or(Ok(1), |meta| {
                meta.0
                    .checked_add(1)
                    .ok_or(SearchError::Invalid("generation overflow"))
            })?;
            let dir = crate::generation::allocate_generation_dir(&root, next_gen)?;
            let directory = MmapDirectory::open(path.join(&dir))?;
            let index = Index::create(directory, expected, Default::default())?;
            index
                .tokenizers()
                .register("noko_text", text_analyzer.clone());
            index
                .tokenizers()
                .register("noko_raw_trigram", analyzer::raw_trigram_analyzer());
            let mut writer: IndexWriter<TantivyDocument> = index.writer(WRITER_HEAP_BYTES)?;
            writer.commit()?;
            drop(writer);
            let _ = index.reader()?;
            crate::generation::sync_generation_and_parent(&root, &dir)?;
            let unverified = metadata_lost || previous.as_ref().is_some_and(|meta| meta.2);
            watermark.reset_for_recovery(
                next_gen,
                &dir,
                unverified,
                SCHEMA_VERSION,
                provider.identity(),
            )?;
            crate::generation::cleanup_retired_generations(&root, &path, &dir, None, true)?;
            (
                index,
                next_gen,
                dir,
                if was_initialized {
                    OpenState::Recovered
                } else {
                    OpenState::Initialized
                },
            )
        };
        index
            .tokenizers()
            .register("noko_text", text_analyzer.clone());
        index
            .tokenizers()
            .register("noko_raw_trigram", analyzer::raw_trigram_analyzer());
        let child = root.open_dir(&active_dir)?;
        let (generation_lock, _) = child.open_lock_file("reader.lock", 0o600)?;
        lock_with_deadline(&generation_lock, false, timeout)?;
        let reader = index.reader()?;
        lifecycle_lock.unlock()?;
        sync_lock.unlock()?;
        Ok(Self {
            index,
            reader,
            _generation_lock: generation_lock,
            fields,
            watermark,
            path,
            rebuilt: open_state != OpenState::Existing,
            analyzer_identity: provider.identity().to_owned(),
            active_gen,
            active_dir,
            open_state,
            text_analyzer,
        })
    }
    fn try_open_existing(
        root: &noko_fsafe::Root,
        path: &Path,
        provider: &dyn analyzer::AnalyzerProvider,
        timeout: std::time::Duration,
    ) -> Result<Option<Self>> {
        let (lifecycle, _) = root.open_lock_file("lifecycle.lock", 0o600)?;
        lock_with_deadline(&lifecycle, false, timeout)?;
        if crate::generation::enrollment_loss_marker_exists(path)? {
            return Ok(None);
        }
        let watermark = Watermark::open(&path.join("sync.sqlite"))?;
        let Some((active_gen, active_dir, _)) = watermark.meta()? else {
            return Ok(None);
        };
        for source in ["tasks", "knowledge"] {
            if !matches!(watermark.get(source)?, Some((_, version, identity)) if version == SCHEMA_VERSION && identity == provider.identity())
            {
                return Ok(None);
            }
        }
        crate::generation::validate_gen_dir_name(&active_dir)?;
        let child = root.open_dir(&active_dir)?;
        let (pin, _) = child.open_lock_file("reader.lock", 0o600)?;
        lock_with_deadline(&pin, false, timeout)?;
        let index = Index::open(MmapDirectory::open(path.join(&active_dir))?)?;
        let (expected, fields) = SearchSchema::build();
        if index.schema() != expected {
            return Ok(None);
        }
        let text_analyzer = provider.analyzer();
        index
            .tokenizers()
            .register("noko_text", text_analyzer.clone());
        index
            .tokenizers()
            .register("noko_raw_trigram", analyzer::raw_trigram_analyzer());
        let reader = index.reader()?;
        lifecycle.unlock()?;
        Ok(Some(Self {
            index,
            fields,
            reader,
            _generation_lock: pin,
            watermark,
            path: path.to_path_buf(),
            rebuilt: false,
            analyzer_identity: provider.identity().to_owned(),
            active_gen,
            active_dir,
            open_state: OpenState::Existing,
            text_analyzer,
        }))
    }
    /// Whether opening required a rebuild.
    pub fn was_rebuilt(&self) -> bool {
        self.rebuilt
    }
    /// Path containing the index and its watermark.
    pub fn path(&self) -> &Path {
        &self.path
    }
    /// State observed when this handle opened.
    pub fn open_state(&self) -> OpenState {
        self.open_state
    }
    /// Filesystem path of this handle's pinned generation.
    pub fn active_generation_path(&self) -> PathBuf {
        self.path.join(&self.active_dir)
    }

    /// Rebind a stale handle while the caller holds the exclusive sync lock.
    pub(crate) fn rebind_locked(&mut self, root: &noko_fsafe::Root) -> Result<()> {
        if !self.path.join("sync.sqlite").try_exists()? {
            return Err(SearchError::Invalid("missing sync metadata"));
        }
        self.watermark = Watermark::open(&self.path.join("sync.sqlite"))?;
        if crate::generation::enrollment_loss_marker_exists(&self.path)? {
            self.watermark.set_enrollment_unverified(true)?;
        }
        let (generation, directory, _) = self
            .watermark
            .meta()?
            .ok_or(SearchError::Invalid("missing active generation"))?;
        for source in ["tasks", "knowledge"] {
            match self.watermark.get(source)? {
                Some((_, version, identity))
                    if version == SCHEMA_VERSION && identity == self.analyzer_identity => {}
                _ => return Err(SearchError::Invalid("incompatible active generation")),
            }
        }
        if generation != self.active_gen || directory != self.active_dir {
            crate::generation::validate_gen_dir_name(&directory)?;
            let (lifecycle, _) = root.open_lock_file("lifecycle.lock", 0o600)?;
            lock_with_deadline(&lifecycle, false, std::time::Duration::from_secs(5))?;
            let child = root.open_dir(&directory)?;
            let (pin, _) = child.open_lock_file("reader.lock", 0o600)?;
            lock_with_deadline(&pin, false, std::time::Duration::from_secs(5))?;
            let index = Index::open(MmapDirectory::open(self.path.join(&directory))?)?;
            let (schema, fields) = SearchSchema::build();
            if index.schema() != schema {
                return Err(SearchError::Invalid("incompatible active schema"));
            }
            index
                .tokenizers()
                .register("noko_text", self.text_analyzer.clone());
            index
                .tokenizers()
                .register("noko_raw_trigram", analyzer::raw_trigram_analyzer());
            let reader = index.reader()?;
            self.index = index;
            self.fields = fields;
            self.reader = reader;
            self._generation_lock = pin;
            self.active_gen = generation;
            self.active_dir = directory;
            lifecycle.unlock()?;
        }
        self.reader.reload()?;
        Ok(())
    }
    /// Return the last committed source sequence.
    pub fn applied_seq(&self, source: &str) -> Result<u64> {
        Ok(self.watermark.get(source)?.map_or(0, |v| v.0))
    }
    /// Synchronize directly from the public source stores.
    pub fn sync_from_stores(
        &mut self,
        tasks: &dyn noko_tasks::TaskStore,
        knowledge: &dyn KnowledgeStore,
    ) -> Result<()> {
        self.sync(
            &crate::adapters::StoreTaskChangeFeed { store: tasks },
            knowledge,
        )
    }
    /// Synchronize changes. Task feed must replay all changes from zero after rebuild.
    /// The `TaskKnowledgeModel.watermark_never_exceeds_durable_index_commit`
    /// invariant requires the index commit to succeed before cursor advancement.
    pub fn sync(
        &mut self,
        tasks: &dyn TaskChangeFeed,
        knowledge: &dyn KnowledgeStore,
    ) -> Result<()> {
        self.sync_with_commit(tasks, knowledge, || Ok(()))
    }
    /// Apply all supplied change feeds through their current durable cursors.
    pub fn index(&mut self, sources: &SearchSources<'_>) -> Result<IndexReport> {
        self.index_with_commit(sources, || Ok(()))
    }
    /// Apply changes directly from the public stores.
    pub fn index_from_stores<'a>(
        &mut self,
        tasks: &'a dyn noko_tasks::TaskStore,
        knowledge: &'a dyn KnowledgeStore,
        memories: &'a [&'a noko_memory::store::MemoryStore<'a>],
    ) -> Result<IndexReport> {
        self.index(&SearchSources {
            tasks: &crate::adapters::StoreTaskChangeFeed { store: tasks },
            knowledge,
            memories,
        })
    }
    /// Synchronize with an injectable pre-commit failure for fault testing.
    pub(crate) fn sync_with_commit(
        &mut self,
        tasks: &dyn TaskChangeFeed,
        knowledge: &dyn KnowledgeStore,
        before_commit: impl FnOnce() -> Result<()>,
    ) -> Result<()> {
        self.index_with_commit(
            &SearchSources {
                tasks,
                knowledge,
                memories: &[],
            },
            before_commit,
        )
        .map(|_| ())
    }
    fn index_with_commit(
        &mut self,
        sources: &SearchSources<'_>,
        before_commit: impl FnOnce() -> Result<()>,
    ) -> Result<IndexReport> {
        let root = noko_fsafe::Root::open(&self.path, true, None)?;
        let (sync_lock, _) = root.open_lock_file("sync.lock", 0o600)?;
        lock_with_deadline(&sync_lock, true, std::time::Duration::from_secs(5))?;
        self.rebind_locked(&root)?;
        self.index_locked(sources, before_commit)
    }

    pub(crate) fn index_locked(
        &mut self,
        sources: &SearchSources<'_>,
        before_commit: impl FnOnce() -> Result<()>,
    ) -> Result<IndexReport> {
        self.index_locked_with_pins(sources, before_commit)
            .map(|(report, _)| report)
    }

    pub(crate) fn index_locked_with_pins(
        &mut self,
        sources: &SearchSources<'_>,
        before_commit: impl FnOnce() -> Result<()>,
    ) -> Result<(IndexReport, Vec<(std::path::PathBuf, noko_fsafe::Root)>)> {
        use tantivy::{collector::Count, query::TermQuery, schema::IndexRecordOption};
        let tasks = sources.tasks;
        let knowledge = sources.knowledge;
        let pinned = crate::memory::prepare_memory_sources(sources.memories, &mut self.watermark)?;
        let searcher = self.reader.searcher();
        let mut batch_live = std::collections::HashMap::<String, bool>::new();
        let mut documents_indexed = 0_u64;
        let mut documents_deleted = 0_u64;
        let mut task_seq = self.applied_seq("tasks")?;
        let mut knowledge_seq = self.applied_seq("knowledge")?;
        let task_changes = tasks.changes_since(task_seq)?;
        // Nothing to apply: skip the writer allocation, commit and reload. The
        // watermark write is kept so its state is exactly what a no-op commit left.
        let mut pending_knowledge = None;
        if task_changes.is_empty() && sources.memories.is_empty() {
            let first = knowledge.changes_since(knowledge_seq, 512)?;
            if first.is_empty() {
                before_commit()?;
                self.watermark.set_many(
                    &[("tasks", task_seq), ("knowledge", knowledge_seq)],
                    SCHEMA_VERSION,
                    &self.analyzer_identity,
                )?;
                // Another handle on the same path may have committed since this
                // reader last loaded; keep the reload the full path always did.
                self.reader.reload()?;
                return Ok((self.report(0, 0)?, Vec::new()));
            }
            pending_knowledge = Some(first);
        }
        let mut writer = self.index.writer(WRITER_HEAP_BYTES)?;
        for change in task_changes {
            if change.seq <= task_seq {
                return Err(SearchError::Invalid("unordered task change"));
            }
            if let Some(ref doc) = change.document
                && (doc.doc_key != change.doc_key || !doc.doc_key.starts_with("item:"))
            {
                return Err(SearchError::Invalid("invalid task document key"));
            }
            let term = Term::from_field_text(self.fields.doc_key, &change.doc_key);
            let live = match batch_live.get(&change.doc_key) {
                Some(live) => *live,
                None => {
                    searcher.search(
                        &TermQuery::new(term.clone(), IndexRecordOption::Basic),
                        &Count,
                    )? > 0
                }
            };
            writer.delete_term(term);
            if let Some(doc) = change.document {
                self.add(&writer, &doc)?;
                documents_indexed += 1;
                batch_live.insert(change.doc_key, true);
            } else {
                documents_deleted += u64::from(live);
                batch_live.insert(change.doc_key, false);
            }
            task_seq = change.seq;
        }
        loop {
            let changes = match pending_knowledge.take() {
                Some(changes) => changes,
                None => knowledge.changes_since(knowledge_seq, 512)?,
            };
            if changes.is_empty() {
                break;
            }
            for change in changes {
                if change.seq <= knowledge_seq {
                    return Err(SearchError::Invalid("unordered knowledge change"));
                }
                if change.entity_kind == "note" {
                    let id = uuid::Uuid::parse_str(&change.entity_id)
                        .map_err(|_| SearchError::Invalid("invalid note id"))?;
                    let key = format!("note:{id}");
                    let term = Term::from_field_text(self.fields.doc_key, &key);
                    let live = match batch_live.get(&key) {
                        Some(live) => *live,
                        None => {
                            searcher.search(
                                &TermQuery::new(term.clone(), IndexRecordOption::Basic),
                                &Count,
                            )? > 0
                        }
                    };
                    writer.delete_term(term);
                    if let Some(note) = knowledge.get_note(NoteId(id))? {
                        let classes = note
                            .tags
                            .iter()
                            .map(|(class, _)| match class {
                                TagClass::Topic => "topic".to_owned(),
                                TagClass::Category => "category".to_owned(),
                                TagClass::ChatLog => "chatlog".to_owned(),
                                TagClass::Decision => "decision".to_owned(),
                                TagClass::Person => "person".to_owned(),
                                TagClass::Event => "event".to_owned(),
                                TagClass::Custom(s) => s.clone(),
                            })
                            .collect();
                        self.add(
                            &writer,
                            &SearchDocument {
                                doc_key: key.clone(),
                                kind: "note".into(),
                                topic: note.topic,
                                classes,
                                library: Some(note.library),
                                title: note.title,
                                body: note.body_markdown,
                                updated_at: change.at,
                            },
                        )?;
                        documents_indexed += 1;
                        batch_live.insert(key, true);
                    } else {
                        documents_deleted += u64::from(live);
                        batch_live.insert(key, false);
                    }
                }
                knowledge_seq = change.seq;
            }
        }
        let memory = crate::memory::replay_memory_sources(
            &self.index,
            self.fields,
            &writer,
            sources.memories,
            &pinned,
            false,
            &mut self.watermark,
        )?;
        documents_indexed += memory.documents_indexed;
        documents_deleted += memory.documents_deleted;
        before_commit()?;
        crate::memory::verify_memory_roots(sources.memories, &pinned)?;
        writer.commit()?;
        self.reader.reload()?;
        let mut entries = memory.entries;
        entries.push(("tasks".to_owned(), task_seq, String::new()));
        entries.push(("knowledge".to_owned(), knowledge_seq, String::new()));
        self.watermark.update_sync_state(
            &entries,
            &memory.deleted_sources,
            SCHEMA_VERSION,
            &self.analyzer_identity,
        )?;
        let mut replay_pins = Vec::with_capacity(pinned.len());
        for (source, root) in pinned {
            let store = sources
                .memories
                .iter()
                .find(|store| store.source_id().is_ok_and(|id| id == source))
                .ok_or(SearchError::Invalid("memory source changed during replay"))?;
            replay_pins.push((store.root().to_path_buf(), root));
        }
        Ok((
            self.report(documents_indexed, documents_deleted)?,
            replay_pins,
        ))
    }
    fn report(&mut self, documents_indexed: u64, documents_deleted: u64) -> Result<IndexReport> {
        let rebuilt = std::mem::replace(&mut self.rebuilt, false);
        let rebuild_reason = if rebuilt {
            Some(match self.open_state {
                OpenState::Initialized => RebuildReason::Initialized,
                _ => RebuildReason::Recovered,
            })
        } else {
            None
        };
        let applied_sequences = self
            .watermark
            .all_states()?
            .into_iter()
            .map(|(source, seq, _, _, _)| (source, seq))
            .collect();
        Ok(IndexReport {
            documents_indexed,
            documents_deleted,
            applied_sequences,
            rebuilt,
            rebuild_reason,
            generation: self.active_gen,
        })
    }
    fn add(&self, writer: &IndexWriter, input: &SearchDocument) -> Result<()> {
        let f = self.fields;
        let mut doc = TantivyDocument::default();
        doc.add_text(f.doc_key, &input.doc_key);
        doc.add_text(f.kind, &input.kind);
        let topic = input.topic.as_deref().unwrap_or(schema::LOCAL_OWNER_SCOPE);
        doc.add_facet(f.topic, schema::topic_facet(topic));
        for class in &input.classes {
            doc.add_facet(f.class, Facet::from_path(["class", class]));
        }
        if let Some(library) = &input.library {
            doc.add_facet(f.library, Facet::from_path(["library", library]));
        }
        doc.add_text(f.title, &input.title);
        doc.add_text(f.body, &input.body);
        doc.add_text(f.updated_at, &input.updated_at);
        writer.add_document(doc)?;
        Ok(())
    }
}

pub(crate) fn lock_with_deadline(
    file: &std::fs::File,
    exclusive: bool,
    timeout: std::time::Duration,
) -> Result<()> {
    let start = std::time::Instant::now();
    loop {
        let result = if exclusive {
            file.try_lock()
        } else {
            file.try_lock_shared()
        };
        match result {
            Ok(()) => return Ok(()),
            Err(std::fs::TryLockError::WouldBlock) if start.elapsed() < timeout => {
                std::thread::sleep(
                    std::time::Duration::from_millis(10)
                        .min(timeout.saturating_sub(start.elapsed())),
                );
            }
            Err(std::fs::TryLockError::WouldBlock) => return Err(SearchError::LockTimeout),
            Err(std::fs::TryLockError::Error(error)) => return Err(error.into()),
        }
    }
}
