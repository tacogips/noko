#![forbid(unsafe_code)]
//! Literal, authorization-scoped memory search and source replay.
use std::collections::BTreeSet;

use noko_memory::store::{
    EntryId, MemoryEntry, MemoryError, MemoryId, MemoryStore, MemoryTextSearcher, SearchQuery,
};
use tantivy::collector::{Collector, SegmentCollector};
use tantivy::query::{AllQuery, BooleanQuery, Occur, PhraseQuery, Query, TermQuery};
use tantivy::schema::{IndexRecordOption, Value};
use tantivy::{DocId, Score, SegmentOrdinal, SegmentReader, TantivyDocument, Term};

use crate::indexer::SearchIndex;
use crate::schema::{LOCAL_OWNER_SCOPE, topic_facet};

struct MemoryCandidates {
    body: tantivy::schema::Field,
    entry_id: tantivy::schema::Field,
    text: String,
}

struct MemorySegmentCandidates {
    body: tantivy::schema::Field,
    entry_id: tantivy::schema::Field,
    text: String,
    store: tantivy::store::StoreReader,
    ids: BTreeSet<EntryId>,
    error: Option<tantivy::TantivyError>,
}

impl Collector for MemoryCandidates {
    type Fruit = Vec<EntryId>;
    type Child = MemorySegmentCandidates;

    fn for_segment(
        &self,
        _: SegmentOrdinal,
        reader: &SegmentReader,
    ) -> tantivy::Result<Self::Child> {
        Ok(MemorySegmentCandidates {
            body: self.body,
            entry_id: self.entry_id,
            text: self.text.clone(),
            store: reader.get_store_reader(10)?,
            ids: BTreeSet::new(),
            error: None,
        })
    }

    fn requires_scoring(&self) -> bool {
        false
    }

    fn merge_fruits(
        &self,
        fruits: Vec<<Self::Child as SegmentCollector>::Fruit>,
    ) -> tantivy::Result<Self::Fruit> {
        let mut ids = BTreeSet::new();
        for (segment_ids, error) in fruits {
            if let Some(error) = error {
                return Err(error);
            }
            ids.extend(segment_ids);
        }
        Ok(ids.into_iter().collect())
    }
}

impl SegmentCollector for MemorySegmentCandidates {
    type Fruit = (BTreeSet<EntryId>, Option<tantivy::TantivyError>);

    fn collect(&mut self, doc: DocId, _: Score) {
        if self.error.is_some() {
            return;
        }
        match self.store.get::<TantivyDocument>(doc) {
            Ok(document) => {
                if document
                    .get_first(self.body)
                    .and_then(|v| v.as_str())
                    .is_some_and(|body| body.contains(&self.text))
                    && let Some(id) = document.get_first(self.entry_id).and_then(|v| v.as_i64())
                {
                    self.ids.insert(id);
                }
            }
            Err(error) => self.error = Some(error),
        }
    }

    fn harvest(self) -> Self::Fruit {
        (self.ids, self.error)
    }
}

fn exact_term(field: tantivy::schema::Field, value: &str) -> Box<dyn Query> {
    Box::new(TermQuery::new(
        Term::from_field_text(field, value),
        IndexRecordOption::Basic,
    ))
}

fn trigram_query(field: tantivy::schema::Field, text: &str) -> Box<dyn Query> {
    let offsets: Vec<usize> = text
        .char_indices()
        .map(|(i, _)| i)
        .chain(std::iter::once(text.len()))
        .collect();
    let count = offsets.len().saturating_sub(1);
    if count < 3 {
        return Box::new(AllQuery);
    }
    let grams: Vec<_> = (0..(count - 2).min(64))
        .map(|i| {
            (
                i,
                Term::from_field_text(field, &text[offsets[i]..offsets[i + 3]]),
            )
        })
        .collect();
    if grams.len() == 1 {
        Box::new(TermQuery::new(
            grams[0].1.clone(),
            IndexRecordOption::WithFreqsAndPositions,
        ))
    } else {
        Box::new(PhraseQuery::new_with_offset(grams))
    }
}

impl SearchIndex {
    /// Incrementally synchronize one memory root without opening other stores.
    pub fn sync_memory_store(
        &mut self,
        store: &MemoryStore<'_>,
    ) -> crate::error::Result<crate::indexer::IndexReport> {
        self.sync_memory_store_after_commit(store, || Ok(()))
    }

    pub(crate) fn sync_memory_store_after_commit(
        &mut self,
        store: &MemoryStore<'_>,
        after_commit: impl FnOnce() -> crate::error::Result<()>,
    ) -> crate::error::Result<crate::indexer::IndexReport> {
        let root = noko_fsafe::Root::open(&self.path, true, None)?;
        let (lock, _) = root.open_lock_file("sync.lock", 0o600)?;
        crate::indexer::lock_with_deadline(&lock, true, std::time::Duration::from_secs(5))?;
        self.rebind_locked(&root)?;
        let pinned = prepare_memory_sources(&[store], &mut self.watermark)?;
        let mut writer = self.index.writer(50_000_000)?;
        let result = replay_memory_sources(
            &self.index,
            self.fields,
            &writer,
            &[store],
            &pinned,
            false,
            &mut self.watermark,
        )?;
        verify_memory_roots(&[store], &pinned)?;
        writer.commit()?;
        after_commit()?;
        self.reader.reload()?;
        self.watermark.update_sync_state(
            &result.entries,
            &result.deleted_sources,
            crate::schema::SCHEMA_VERSION,
            &self.analyzer_identity,
        )?;
        let applied_sequences = self
            .watermark
            .all_states()?
            .into_iter()
            .map(|(source, seq, _, _, _)| (source, seq))
            .collect();
        let rebuilt = std::mem::replace(&mut self.rebuilt, false);
        let rebuild_reason = if rebuilt {
            Some(match self.open_state {
                crate::indexer::OpenState::Initialized => {
                    crate::indexer::RebuildReason::Initialized
                }
                _ => crate::indexer::RebuildReason::Recovered,
            })
        } else {
            None
        };
        Ok(crate::indexer::IndexReport {
            documents_indexed: result.documents_indexed,
            documents_deleted: result.documents_deleted,
            applied_sequences,
            rebuilt,
            rebuild_reason,
            generation: self.active_gen,
        })
    }

    /// Search a memory and record references after live-data verification.
    pub fn search_memory(
        &mut self,
        store: &MemoryStore<'_>,
        id: &MemoryId,
        query: &SearchQuery,
    ) -> crate::error::Result<Vec<MemoryEntry>> {
        Ok(store.search(id, query, self)?)
    }

    fn memory_candidates(
        &self,
        source_id: &str,
        id: &MemoryId,
        query: &SearchQuery,
    ) -> crate::error::Result<Vec<EntryId>> {
        let fields = self.fields;
        let mut clauses: Vec<(Occur, Box<dyn Query>)> = vec![
            (
                Occur::Must,
                Box::new(TermQuery::new(
                    Term::from_facet(fields.topic, &topic_facet(LOCAL_OWNER_SCOPE)),
                    IndexRecordOption::Basic,
                )),
            ),
            (Occur::Must, exact_term(fields.kind, "memory")),
            (Occur::Must, exact_term(fields.memory_source, source_id)),
            (Occur::Must, exact_term(fields.memory_id, id.as_str())),
            (Occur::Must, trigram_query(fields.raw_trigrams, &query.text)),
        ];
        if let Some(workflow) = query.workflow_id.as_deref() {
            clauses.push((Occur::Must, exact_term(fields.workflow_id, workflow)));
        }
        let searcher = self.reader.searcher();
        Ok(searcher.search(
            &BooleanQuery::new(clauses),
            &MemoryCandidates {
                body: fields.body,
                entry_id: fields.entry_id,
                text: query.text.clone(),
            },
        )?)
    }
}

impl MemoryTextSearcher for SearchIndex {
    fn search_memory_entries(
        &mut self,
        store: &MemoryStore<'_>,
        id: &MemoryId,
        query: &SearchQuery,
    ) -> std::result::Result<Vec<EntryId>, MemoryError> {
        self.sync_memory_store(store)
            .map_err(|error| MemoryError::Query(error.to_string()))?;
        let source = store.source_id()?;
        self.memory_candidates(&source, id, query)
            .map_err(|error| MemoryError::Query(error.to_string()))
    }
}

/// Validate roots and persist enrollment before any Tantivy commit.
pub(crate) fn prepare_memory_sources(
    stores: &[&MemoryStore<'_>],
    watermark: &mut crate::watermark::Watermark,
) -> crate::error::Result<Vec<(String, noko_fsafe::Root)>> {
    let enrolled = watermark.enrolled_sources()?;
    let mut supplied = BTreeSet::new();
    let mut existing = Vec::new();
    for store in stores {
        let source = store.source_id()?;
        if !supplied.insert(source.clone()) {
            return Err(crate::error::SearchError::Invalid(
                "duplicate memory source",
            ));
        }
        if let Some((root, _)) = store.list_memory_ids_pinned()? {
            existing.push((source, root));
        } else if enrolled.contains(&source) {
            return Err(crate::error::SearchError::Invalid(
                "enrolled memory source missing",
            ));
        }
    }
    watermark.enroll_memory_sources(
        &existing
            .iter()
            .map(|(source, _)| source.clone())
            .collect::<Vec<_>>(),
    )?;
    Ok(existing)
}

pub(crate) struct MemoryReplay {
    pub entries: Vec<(String, u64, String)>,
    pub deleted_sources: Vec<String>,
    pub documents_indexed: u64,
    pub documents_deleted: u64,
}

fn database_query(fields: crate::schema::SearchSchema, source: &str, id: &str) -> BooleanQuery {
    BooleanQuery::new(vec![
        (Occur::Must, exact_term(fields.kind, "memory")),
        (Occur::Must, exact_term(fields.memory_source, source)),
        (Occur::Must, exact_term(fields.memory_id, id)),
    ])
}

pub(crate) fn verify_memory_roots(
    stores: &[&MemoryStore<'_>],
    pinned: &[(String, noko_fsafe::Root)],
) -> crate::error::Result<()> {
    for (source, root) in pinned {
        let store = stores
            .iter()
            .find(|store| store.source_id().is_ok_and(|id| id == *source))
            .ok_or(crate::error::SearchError::Invalid(
                "memory source changed during discovery",
            ))?;
        let current = noko_fsafe::Root::open(store.root(), true, None)?;
        if current.identity() != root.identity() {
            return Err(crate::error::SearchError::Invalid(
                "memory source changed during discovery",
            ));
        }
    }
    Ok(())
}

/// Replay supplied memory changes while the caller holds the sync lock.
pub(crate) fn replay_memory_sources(
    index: &tantivy::Index,
    fields: crate::schema::SearchSchema,
    writer: &tantivy::IndexWriter,
    stores: &[&MemoryStore<'_>],
    pinned: &[(String, noko_fsafe::Root)],
    from_zero: bool,
    watermark: &mut crate::watermark::Watermark,
) -> crate::error::Result<MemoryReplay> {
    use std::collections::{BTreeMap, HashMap};
    use tantivy::collector::Count;
    let states = watermark.all_states()?;
    let reader = index.reader()?;
    reader.reload()?;
    let searcher = reader.searcher();
    let mut batch_live = HashMap::<String, bool>::new();
    let mut out = MemoryReplay {
        entries: Vec::new(),
        deleted_sources: Vec::new(),
        documents_indexed: 0,
        documents_deleted: 0,
    };
    let mut ordered = BTreeMap::new();
    let enrolled = watermark.enrolled_sources()?;
    for store in stores {
        let source = store.source_id()?;
        if store.root_exists()? {
            if ordered.insert(source, *store).is_some() {
                return Err(crate::error::SearchError::Invalid(
                    "duplicate memory source",
                ));
            }
        } else if enrolled.contains(&source) {
            return Err(crate::error::SearchError::Invalid(
                "enrolled memory source missing",
            ));
        }
    }
    for (source, store) in ordered {
        let root = pinned
            .iter()
            .find(|(id, _)| id == &source)
            .map(|(_, root)| root)
            .ok_or(crate::error::SearchError::Invalid(
                "memory source changed during discovery",
            ))?;
        let ids = store.list_memory_ids_in_pinned_root(root)?;
        verify_memory_roots(stores, pinned)?;
        let prefix = format!("memory:{source}:");
        let live_ids: BTreeSet<_> = ids.iter().map(|id| id.as_str()).collect();
        if !from_zero {
            for (key, _, _, _, _) in &states {
                if let Some(id) = key.strip_prefix(&prefix)
                    && !live_ids.contains(id)
                {
                    let query = database_query(fields, &source, id);
                    out.documents_deleted += searcher.search(&query, &Count)? as u64;
                    writer.delete_query(Box::new(query))?;
                    out.deleted_sources.push(key.clone());
                }
            }
        }
        for id in ids {
            let state_key = format!("{prefix}{}", id.as_str());
            let previous = states.iter().find(|(key, _, _, _, _)| key == &state_key);
            let initial_seq = if from_zero {
                0
            } else {
                previous.map_or(0, |state| state.1)
            };
            let (instance, mut changes) = store
                .read_changes_in_pinned_root(root, &id, initial_seq, 512)?
                .ok_or(crate::error::SearchError::Invalid(
                    "memory database disappeared",
                ))?;
            let replaced = !from_zero && previous.is_some_and(|(_, _, _, _, old)| old != &instance);
            if replaced {
                let query = database_query(fields, &source, id.as_str());
                out.documents_deleted += searcher.search(&query, &Count)? as u64;
                writer.delete_query(Box::new(query))?;
            }
            let mut seq = if from_zero || replaced {
                0
            } else {
                previous.map_or(0, |state| state.1)
            };
            if replaced {
                let (new_instance, batch) = store
                    .read_changes_in_pinned_root(root, &id, 0, 512)?
                    .ok_or(crate::error::SearchError::Invalid(
                    "memory database disappeared",
                ))?;
                if new_instance != instance {
                    return Err(crate::error::SearchError::Invalid(
                        "memory database changed during replay",
                    ));
                }
                changes = batch;
            }
            loop {
                if changes.is_empty() {
                    break;
                }
                for (change, record) in changes {
                    if change.seq <= seq {
                        return Err(crate::error::SearchError::Invalid(
                            "unordered memory change",
                        ));
                    }
                    let key = format!("memory:{source}:{}:{}", id.as_str(), change.entry_id);
                    let live = if let Some(value) = batch_live.get(&key) {
                        *value
                    } else if replaced || from_zero {
                        false
                    } else {
                        let term = Term::from_field_text(fields.doc_key, &key);
                        searcher.search(&TermQuery::new(term, IndexRecordOption::Basic), &Count)?
                            > 0
                    };
                    writer.delete_term(Term::from_field_text(fields.doc_key, &key));
                    if let Some(record) = record {
                        let mut doc = TantivyDocument::default();
                        doc.add_text(fields.doc_key, &key);
                        doc.add_text(fields.kind, "memory");
                        doc.add_facet(fields.topic, topic_facet(LOCAL_OWNER_SCOPE));
                        doc.add_text(fields.memory_source, &source);
                        doc.add_text(fields.memory_id, id.as_str());
                        doc.add_text(fields.workflow_id, &record.workflow_id);
                        doc.add_i64(fields.entry_id, record.entry_id);
                        doc.add_text(fields.body, &record.canonical_data);
                        doc.add_text(fields.raw_trigrams, &record.canonical_data);
                        writer.add_document(doc)?;
                        out.documents_indexed += 1;
                        batch_live.insert(key, true);
                    } else {
                        if live {
                            out.documents_deleted += 1;
                        }
                        batch_live.insert(key, false);
                    }
                    seq = change.seq;
                }
                let (new_instance, batch) = store
                    .read_changes_in_pinned_root(root, &id, seq, 512)?
                    .ok_or(crate::error::SearchError::Invalid(
                        "memory database disappeared",
                    ))?;
                if new_instance != instance {
                    return Err(crate::error::SearchError::Invalid(
                        "memory database changed during replay",
                    ));
                }
                changes = batch;
            }
            out.entries.push((state_key, seq, instance));
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pinned_replay_survives_restored_swap_and_rejects_unrestored_swap() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let path = root.join("memory");
        let backup = root.join("memory-backup");
        let clock = noko_clock::SystemClock;
        let store = MemoryStore::new(&path, &clock);
        let id = MemoryId::new("db").unwrap();
        store
            .save(
                &id,
                &MemoryEntry {
                    workflow_id: "w".into(),
                    data: serde_json::json!("value"),
                },
            )
            .unwrap();
        let mut index = SearchIndex::open(&root).unwrap();
        index.sync_memory_store(&store).unwrap();
        let source = store.source_id().unwrap();
        let key = format!("memory:{source}:db");
        let before = index.applied_seq(&key).unwrap();
        let pinned = prepare_memory_sources(&[&store], &mut index.watermark).unwrap();
        std::fs::rename(&path, &backup).unwrap();
        std::fs::create_dir(&path).unwrap();
        assert_eq!(
            store.list_memory_ids_in_pinned_root(&pinned[0].1).unwrap(),
            vec![id]
        );
        assert!(verify_memory_roots(&[&store], &pinned).is_err());
        std::fs::remove_dir(&path).unwrap();
        std::fs::rename(&backup, &path).unwrap();
        let writer = index.index.writer(50_000_000).unwrap();
        let replay = replay_memory_sources(
            &index.index,
            index.fields,
            &writer,
            &[&store],
            &pinned,
            false,
            &mut index.watermark,
        )
        .unwrap();
        assert_eq!(replay.documents_deleted, 0);
        assert!(replay.deleted_sources.is_empty());
        verify_memory_roots(&[&store], &pinned).unwrap();
        drop(writer);
        assert_eq!(index.applied_seq(&key).unwrap(), before);
    }

    #[test]
    fn replay_fails_when_enrolled_root_disappears_after_preparation() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let memory_root = root.join("memory");
        let clock = noko_clock::SystemClock;
        let store = MemoryStore::new(&memory_root, &clock);
        let id = MemoryId::new("db").unwrap();
        store
            .save(
                &id,
                &MemoryEntry {
                    workflow_id: "w".into(),
                    data: serde_json::json!("value"),
                },
            )
            .unwrap();
        let mut index = SearchIndex::open(&root).unwrap();
        let pinned = prepare_memory_sources(&[&store], &mut index.watermark).unwrap();
        let source = store.source_id().unwrap();
        std::fs::remove_dir_all(&memory_root).unwrap();
        let writer = index.index.writer(50_000_000).unwrap();
        assert!(
            replay_memory_sources(
                &index.index,
                index.fields,
                &writer,
                &[&store],
                &pinned,
                false,
                &mut index.watermark
            )
            .is_err()
        );
        assert_eq!(
            index.applied_seq(&format!("memory:{source}:db")).unwrap(),
            0
        );
    }
}
