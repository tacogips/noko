#![forbid(unsafe_code)]
//! Full index replay and durable generation publication.
use crate::{
    analyzer,
    error::{Result, SearchError},
    generation,
    indexer::{
        IndexReport, OpenState, RebuildReason, ReindexOptions, SearchIndex, SearchSources,
        lock_with_deadline,
    },
    schema::{SCHEMA_VERSION, SearchSchema},
    watermark::Watermark,
};
use std::collections::BTreeSet;
use tantivy::{Index, directory::MmapDirectory};

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum ReindexFault {
    BeforeTantivyCommit,
    AfterTantivyCommitBeforeParentSync,
    AfterParentSyncBeforeCutover,
    AfterCutoverBeforeCleanup,
    #[cfg(test)]
    ReplaceMemoryRootBeforeCutover,
}
fn inject(fault: Option<ReindexFault>, boundary: ReindexFault) -> Result<()> {
    if fault == Some(boundary) {
        Err(SearchError::Invalid("injected reindex fault"))
    } else {
        Ok(())
    }
}

fn verify_replay_pins(pins: &[(std::path::PathBuf, noko_fsafe::Root)]) -> Result<()> {
    for (path, pinned) in pins {
        pinned.require_identity()?;
        if noko_fsafe::Root::open(path, true, None)?.identity() != pinned.identity() {
            return Err(SearchError::Invalid(
                "memory source changed before publication",
            ));
        }
    }
    Ok(())
}

#[cfg(test)]
fn replace_memory_root_for_test(
    fault: Option<ReindexFault>,
    pins: &[(std::path::PathBuf, noko_fsafe::Root)],
) -> Result<()> {
    if fault == Some(ReindexFault::ReplaceMemoryRootBeforeCutover) {
        let (path, _) = pins
            .first()
            .ok_or(SearchError::Invalid("missing test memory source"))?;
        std::fs::rename(path, path.with_extension("reindex-backup"))?;
        std::fs::create_dir(path)?;
    }
    Ok(())
}

impl SearchIndex {
    /// Rebuild directly at an application root without opening or discarding a legacy index.
    pub fn reindex_at(
        app_root: &std::path::Path,
        sources: &SearchSources<'_>,
        options: ReindexOptions,
    ) -> Result<(Self, IndexReport)> {
        Self::reindex_at_with_analyzer(
            app_root,
            &analyzer::DefaultAnalyzerProvider,
            sources,
            options,
        )
    }

    /// Rebuild directly using the supplied analyzer.
    pub fn reindex_at_with_analyzer(
        app_root: &std::path::Path,
        provider: &dyn analyzer::AnalyzerProvider,
        sources: &SearchSources<'_>,
        options: ReindexOptions,
    ) -> Result<(Self, IndexReport)> {
        Self::reindex_at_internal(app_root, provider, sources, options, None)
    }
    #[cfg(test)]
    pub(crate) fn reindex_at_with_fault(
        app_root: &std::path::Path,
        provider: &dyn analyzer::AnalyzerProvider,
        sources: &SearchSources<'_>,
        options: ReindexOptions,
        fault: ReindexFault,
    ) -> Result<(Self, IndexReport)> {
        Self::reindex_at_internal(app_root, provider, sources, options, Some(fault))
    }
    fn reindex_at_internal(
        app_root: &std::path::Path,
        provider: &dyn analyzer::AnalyzerProvider,
        sources: &SearchSources<'_>,
        options: ReindexOptions,
        fault: Option<ReindexFault>,
    ) -> Result<(Self, IndexReport)> {
        let path = app_root.join("search-index");
        noko_fsafe::ensure_private_dir(&path, &noko_fsafe::PrivateDirOptions::default())?;
        let root = noko_fsafe::Root::open(&path, true, None)?;
        let (sync_lock, _) = root.open_lock_file("sync.lock", 0o600)?;
        lock_with_deadline(&sync_lock, true, std::time::Duration::from_secs(5))?;
        let mut marker = generation::enrollment_loss_marker_exists(&path)?;
        let mut durable = match Watermark::open(&path.join("sync.sqlite")) {
            Ok(watermark) => watermark,
            Err(SearchError::Sqlite(rusqlite::Error::SqliteFailure(error, _)))
                if matches!(
                    error.code,
                    rusqlite::ErrorCode::DatabaseCorrupt | rusqlite::ErrorCode::NotADatabase
                ) =>
            {
                if !options.allow_omitted_memory_sources {
                    return Err(SearchError::Invalid("omitted or unverified memory sources"));
                }
                let (lifecycle, _) = root.open_lock_file("lifecycle.lock", 0o600)?;
                lock_with_deadline(&lifecycle, true, std::time::Duration::from_secs(5))?;
                generation::mark_enrollment_loss(&root)?;
                marker = true;
                for name in ["sync.sqlite-wal", "sync.sqlite-shm", "sync.sqlite"] {
                    if path.join(name).try_exists()? {
                        root.remove_file(name)?;
                    }
                }
                root.sync_dir(noko_fsafe::SyncMode::StandardFsync)?;
                let watermark = Watermark::open(&path.join("sync.sqlite"))?;
                lifecycle.unlock()?;
                watermark
            }
            Err(error) => return Err(error),
        };
        let previous = durable.meta()?;
        let enrolled = durable.enrolled_sources()?;
        let prior_index = path.join("meta.json").try_exists()?
            || root
                .names_at("")?
                .iter()
                .any(|name| name.starts_with("gen-"));
        let metadata_lost = prior_index && previous.is_none() && durable.all_states()?.is_empty();
        let mut supplied = BTreeSet::new();
        for store in sources.memories {
            let id = store.source_id()?;
            let exists = store.root_exists()?;
            if !options.allow_omitted_memory_sources && enrolled.contains(&id) && !exists {
                return Err(SearchError::Invalid("enrolled memory source missing"));
            }
            if !supplied.insert(id) {
                return Err(SearchError::Invalid("duplicate memory source"));
            }
        }
        if !options.allow_omitted_memory_sources
            && (marker
                || metadata_lost
                || previous.as_ref().is_some_and(|meta| meta.2)
                || enrolled.iter().any(|id| !supplied.contains(id)))
        {
            return Err(SearchError::Invalid("omitted or unverified memory sources"));
        }
        let next = previous.as_ref().map_or(Ok(1), |meta| {
            meta.0
                .checked_add(1)
                .ok_or(SearchError::Invalid("generation overflow"))
        })?;
        let directory = generation::allocate_generation_dir(&root, next)?;
        let (schema, fields) = SearchSchema::build();
        let index = Index::create(
            MmapDirectory::open(path.join(&directory))?,
            schema,
            Default::default(),
        )?;
        let text_analyzer = provider.analyzer();
        index
            .tokenizers()
            .register("noko_text", text_analyzer.clone());
        index
            .tokenizers()
            .register("noko_raw_trigram", analyzer::raw_trigram_analyzer());
        let mut writer: tantivy::IndexWriter<tantivy::TantivyDocument> =
            index.writer(50_000_000)?;
        writer.commit()?;
        drop(writer);
        let reader = index.reader()?;
        let child = root.open_dir(&directory)?;
        let (pin, _) = child.open_lock_file("reader.lock", 0o600)?;
        lock_with_deadline(&pin, false, std::time::Duration::from_secs(5))?;
        let mut watermark = Watermark::in_memory()?;
        watermark.reset_for_recovery(
            next,
            &directory,
            false,
            SCHEMA_VERSION,
            provider.identity(),
        )?;
        let mut staging = SearchIndex {
            index,
            fields,
            reader,
            _generation_lock: pin,
            watermark,
            path: path.clone(),
            rebuilt: false,
            analyzer_identity: provider.identity().to_owned(),
            active_gen: next,
            active_dir: directory.clone(),
            open_state: OpenState::Existing,
            text_analyzer,
        };
        let (mut report, replay_pins) = staging
            .index_locked_with_pins(sources, || inject(fault, ReindexFault::BeforeTantivyCommit))?;
        let _ = staging.index.reader()?;
        inject(fault, ReindexFault::AfterTantivyCommitBeforeParentSync)?;
        generation::sync_generation_and_parent(&root, &directory)?;
        inject(fault, ReindexFault::AfterParentSyncBeforeCutover)?;
        let entries = staging
            .watermark
            .all_states()?
            .into_iter()
            .map(|(source, seq, _, _, instance)| (source, seq, instance))
            .collect::<Vec<_>>();
        let new_enrollment = staging.watermark.enrolled_sources()?;
        let (lifecycle, _) = root.open_lock_file("lifecycle.lock", 0o600)?;
        lock_with_deadline(&lifecycle, true, std::time::Duration::from_secs(5))?;
        #[cfg(test)]
        replace_memory_root_for_test(fault, &replay_pins)?;
        verify_replay_pins(&replay_pins)?;
        durable.publish_generation(
            next,
            &directory,
            &new_enrollment,
            &entries,
            (SCHEMA_VERSION, provider.identity(), marker),
        )?;
        staging.watermark = durable;
        inject(fault, ReindexFault::AfterCutoverBeforeCleanup)?;
        if marker {
            generation::clear_enrollment_loss(&root, &path)?;
            staging.watermark.set_enrollment_unverified(false)?;
        }
        generation::cleanup_retired_generations(&root, &path, &directory, None, true)?;
        lifecycle.unlock()?;
        report.rebuilt = true;
        report.rebuild_reason = Some(RebuildReason::ExplicitReindex);
        report.generation = next;
        Ok((staging, report))
    }

    /// Rebuild directly from public source stores.
    pub fn reindex_stores_at<'a>(
        app_root: &std::path::Path,
        tasks: &'a dyn noko_tasks::TaskStore,
        knowledge: &'a dyn noko_knowledge::KnowledgeStore,
        memories: &'a [&'a noko_memory::store::MemoryStore<'a>],
        options: ReindexOptions,
    ) -> Result<(Self, IndexReport)> {
        Self::reindex_at(
            app_root,
            &SearchSources {
                tasks: &crate::adapters::StoreTaskChangeFeed { store: tasks },
                knowledge,
                memories,
            },
            options,
        )
    }

    /// Rebuild all supplied sources without allowing omitted enrolled memory roots.
    pub fn reindex(&mut self, sources: &SearchSources<'_>) -> Result<IndexReport> {
        self.reindex_with_options(sources, ReindexOptions::default())
    }

    /// Build a new generation before publishing it atomically.
    pub fn reindex_with_options(
        &mut self,
        sources: &SearchSources<'_>,
        options: ReindexOptions,
    ) -> Result<IndexReport> {
        self.reindex_internal(sources, options, None, None)
    }
    #[cfg(test)]
    pub(crate) fn reindex_with_fault(
        &mut self,
        sources: &SearchSources<'_>,
        options: ReindexOptions,
        fault: ReindexFault,
    ) -> Result<IndexReport> {
        self.reindex_internal(sources, options, Some(fault), None)
    }
    #[cfg(test)]
    pub(crate) fn reindex_with_pause(
        &mut self,
        sources: &SearchSources<'_>,
        pause: &dyn Fn(),
    ) -> Result<IndexReport> {
        self.reindex_internal(sources, ReindexOptions::default(), None, Some(pause))
    }
    fn reindex_internal(
        &mut self,
        sources: &SearchSources<'_>,
        options: ReindexOptions,
        fault: Option<ReindexFault>,
        pause: Option<&dyn Fn()>,
    ) -> Result<IndexReport> {
        let root = noko_fsafe::Root::open(&self.path, true, None)?;
        let (sync_lock, _) = root.open_lock_file("sync.lock", 0o600)?;
        lock_with_deadline(&sync_lock, true, std::time::Duration::from_secs(5))?;
        self.rebind_locked(&root)?;
        let marker = generation::enrollment_loss_marker_exists(&self.path)?;
        let (_, _, unverified) = self
            .watermark
            .meta()?
            .ok_or(SearchError::Invalid("missing active generation"))?;
        let old_enrollment = self.watermark.enrolled_sources()?;
        let mut supplied = BTreeSet::new();
        for store in sources.memories {
            let id = store.source_id()?;
            let exists = store.root_exists()?;
            if !options.allow_omitted_memory_sources && old_enrollment.contains(&id) && !exists {
                return Err(SearchError::Invalid("enrolled memory source missing"));
            }
            if !supplied.insert(id) {
                return Err(SearchError::Invalid("duplicate memory source"));
            }
        }
        if !options.allow_omitted_memory_sources
            && (marker || unverified || old_enrollment.iter().any(|id| !supplied.contains(id)))
        {
            return Err(SearchError::Invalid("omitted or unverified memory sources"));
        }
        let next = self
            .active_gen
            .checked_add(1)
            .ok_or(SearchError::Invalid("generation overflow"))?;
        let directory = generation::allocate_generation_dir(&root, next)?;
        if let Some(pause) = pause {
            pause();
        }
        let (schema, fields) = SearchSchema::build();
        let index = Index::create(
            MmapDirectory::open(self.path.join(&directory))?,
            schema,
            Default::default(),
        )?;
        index
            .tokenizers()
            .register("noko_text", self.text_analyzer.clone());
        index
            .tokenizers()
            .register("noko_raw_trigram", analyzer::raw_trigram_analyzer());
        let mut writer: tantivy::IndexWriter<tantivy::TantivyDocument> =
            index.writer(50_000_000)?;
        writer.commit()?;
        drop(writer);
        let reader = index.reader()?;
        let child = root.open_dir(&directory)?;
        let (pin, _) = child.open_lock_file("reader.lock", 0o600)?;
        lock_with_deadline(&pin, false, std::time::Duration::from_secs(5))?;
        let mut watermark = Watermark::in_memory()?;
        watermark.reset_for_recovery(
            next,
            &directory,
            false,
            SCHEMA_VERSION,
            &self.analyzer_identity,
        )?;
        let mut staging = SearchIndex {
            index,
            fields,
            reader,
            _generation_lock: pin,
            watermark,
            path: self.path.clone(),
            rebuilt: false,
            analyzer_identity: self.analyzer_identity.clone(),
            active_gen: next,
            active_dir: directory.clone(),
            open_state: OpenState::Existing,
            text_analyzer: self.text_analyzer.clone(),
        };
        let (mut report, replay_pins) = staging
            .index_locked_with_pins(sources, || inject(fault, ReindexFault::BeforeTantivyCommit))?;
        let _ = staging.index.reader()?;
        inject(fault, ReindexFault::AfterTantivyCommitBeforeParentSync)?;
        generation::sync_generation_and_parent(&root, &directory)?;
        inject(fault, ReindexFault::AfterParentSyncBeforeCutover)?;
        let entries = staging
            .watermark
            .all_states()?
            .into_iter()
            .map(|(source, seq, _, _, instance)| (source, seq, instance))
            .collect::<Vec<_>>();
        let enrolled = staging.watermark.enrolled_sources()?;
        let (lifecycle, _) = root.open_lock_file("lifecycle.lock", 0o600)?;
        lock_with_deadline(&lifecycle, true, std::time::Duration::from_secs(5))?;
        #[cfg(test)]
        replace_memory_root_for_test(fault, &replay_pins)?;
        verify_replay_pins(&replay_pins)?;
        self.watermark.publish_generation(
            next,
            &directory,
            &enrolled,
            &entries,
            (SCHEMA_VERSION, &self.analyzer_identity, marker),
        )?;
        self.index = staging.index;
        self.fields = staging.fields;
        self.reader = staging.reader;
        self._generation_lock = staging._generation_lock;
        self.active_gen = next;
        self.active_dir = directory.clone();
        self.rebuilt = false;
        inject(fault, ReindexFault::AfterCutoverBeforeCleanup)?;
        if marker {
            generation::clear_enrollment_loss(&root, &self.path)?;
            self.watermark.set_enrollment_unverified(false)?;
        }
        generation::cleanup_retired_generations(&root, &self.path, &directory, None, true)?;
        lifecycle.unlock()?;
        report.rebuilt = true;
        report.rebuild_reason = Some(RebuildReason::ExplicitReindex);
        report.generation = next;
        Ok(report)
    }
}
