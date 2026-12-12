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
/// Search index under the application root.
pub struct SearchIndex {
    pub(crate) index: Index,
    pub(crate) fields: SearchSchema,
    pub(crate) reader: tantivy::IndexReader,
    _lifecycle_lock: std::fs::File,
    watermark: Watermark,
    path: PathBuf,
    rebuilt: bool,
    analyzer_identity: String,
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
        let (lifecycle_lock, _) = root.open_lock_file("lifecycle.lock", 0o600)?;
        lock_with_deadline(&lifecycle_lock, false, timeout)?;
        let _ = root.open_lock_file("sync.lock", 0o600)?;
        let mut watermark = Watermark::open(&path.join("sync.sqlite"))?;
        let (expected, fields) = SearchSchema::build();
        let exists = path.join("meta.json").try_exists()?;
        let mut mismatch = false;
        for source in ["tasks", "knowledge"] {
            match watermark.get(source)? {
                Some((_, version, identity)) => {
                    mismatch |= version != SCHEMA_VERSION || identity != provider.identity()
                }
                None => mismatch |= exists,
            }
        }
        let directory = MmapDirectory::open(&path)?;
        let opened = if exists && !mismatch {
            match Index::open(directory) {
                Ok(index) if index.schema() == expected => match index.reader() {
                    Ok(_) => Some(index),
                    Err(tantivy::TantivyError::DataCorruption(_))
                    | Err(tantivy::TantivyError::OpenReadError(
                        tantivy::directory::error::OpenReadError::FileDoesNotExist(_),
                    )) => None,
                    Err(error) => return Err(error.into()),
                },
                Ok(_) => None,
                Err(tantivy::TantivyError::DataCorruption(_)) => None,
                Err(error) => return Err(error.into()),
            }
        } else {
            None
        };
        let upgraded = opened.is_none();
        let opened = if upgraded {
            lifecycle_lock.unlock()?;
            lock_with_deadline(&lifecycle_lock, true, timeout)?;
            // Another process may have rebuilt while this opener waited.
            let valid_versions = ["tasks", "knowledge"].into_iter().all(|source|
                matches!(watermark.get(source), Ok(Some((_, version, identity))) if version == SCHEMA_VERSION && identity == provider.identity()));
            if valid_versions {
                let candidate = MmapDirectory::open(&path)
                    .ok()
                    .and_then(|d| Index::open(d).ok());
                candidate.filter(|i| i.schema() == expected && i.reader().is_ok())
            } else {
                None
            }
        } else {
            opened
        };
        let rebuilt = opened.is_none();
        let index = if let Some(index) = opened {
            index
        } else {
            // A missing version marker forces another rebuild if interruption occurs.
            watermark.reset()?;
            // Keep the sync database open and remove only index files in the private directory.
            for entry in std::fs::read_dir(&path)? {
                let entry = entry?;
                let name = entry.file_name();
                let name = name
                    .to_str()
                    .ok_or(SearchError::Invalid("invalid index filename"))?;
                if name.starts_with("sync.sqlite")
                    || name == "lifecycle.lock"
                    || name == "sync.lock"
                {
                    continue;
                }
                if entry.file_type()?.is_file() {
                    root.remove_file(name)?;
                } else {
                    return Err(SearchError::Invalid("unexpected index entry"));
                }
            }
            let directory = MmapDirectory::open(&path)?;
            Index::create(directory, expected, Default::default())?
        };
        index
            .tokenizers()
            .register("noko_text", provider.analyzer());
        // Initialize a version marker even for an empty index.
        if rebuilt {
            watermark.set_many(
                &[("tasks", 0), ("knowledge", 0)],
                SCHEMA_VERSION,
                provider.identity(),
            )?;
        }
        if upgraded {
            lock_with_deadline(&lifecycle_lock, false, timeout)?;
        }
        let reader = index.reader()?;
        Ok(Self {
            index,
            reader,
            _lifecycle_lock: lifecycle_lock,
            fields,
            watermark,
            path,
            rebuilt,
            analyzer_identity: provider.identity().to_owned(),
        })
    }
    /// Whether opening required a rebuild.
    pub fn was_rebuilt(&self) -> bool {
        self.rebuilt
    }
    /// Path containing the index and its watermark.
    pub fn path(&self) -> &Path {
        &self.path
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
    /// Synchronize with an injectable pre-commit failure for fault testing.
    pub(crate) fn sync_with_commit(
        &mut self,
        tasks: &dyn TaskChangeFeed,
        knowledge: &dyn KnowledgeStore,
        before_commit: impl FnOnce() -> Result<()>,
    ) -> Result<()> {
        let root = noko_fsafe::Root::open(&self.path, true, None)?;
        let (sync_lock, _) = root.open_lock_file("sync.lock", 0o600)?;
        lock_with_deadline(&sync_lock, true, std::time::Duration::from_secs(5))?;
        let mut task_seq = self.applied_seq("tasks")?;
        let mut knowledge_seq = self.applied_seq("knowledge")?;
        let task_changes = tasks.changes_since(task_seq)?;
        // Nothing to apply: skip the writer allocation, commit and reload. The
        // watermark write is kept so its state is exactly what a no-op commit left.
        let mut pending_knowledge = None;
        if task_changes.is_empty() {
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
                return Ok(());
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
            writer.delete_term(Term::from_field_text(self.fields.doc_key, &change.doc_key));
            if let Some(doc) = change.document {
                self.add(&writer, &doc)?;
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
                    writer.delete_term(Term::from_field_text(self.fields.doc_key, &key));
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
                                doc_key: key,
                                kind: "note".into(),
                                topic: note.topic,
                                classes,
                                library: Some(note.library),
                                title: note.title,
                                body: note.body_markdown,
                                updated_at: change.at,
                            },
                        )?;
                    }
                }
                knowledge_seq = change.seq;
            }
        }
        before_commit()?;
        writer.commit()?;
        self.reader.reload()?;
        self.watermark.set_many(
            &[("tasks", task_seq), ("knowledge", knowledge_seq)],
            SCHEMA_VERSION,
            &self.analyzer_identity,
        )?;
        Ok(())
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

fn lock_with_deadline(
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
