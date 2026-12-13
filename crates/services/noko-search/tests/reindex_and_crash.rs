#![forbid(unsafe_code)]
mod common;
use noko_search::{
    SearchDocument, SearchIndex, SearchSources, TaskChange, TaskChangeFeed,
    retrieve::{RetrievalQuery, SearchScope},
};

struct Feed(Vec<TaskChange>);
impl TaskChangeFeed for Feed {
    fn changes_since(&self, seq: u64) -> noko_search::Result<Vec<TaskChange>> {
        Ok(self
            .0
            .iter()
            .filter(|entry| entry.seq > seq)
            .cloned()
            .collect())
    }
}
fn change(seq: u64, title: &str) -> TaskChange {
    TaskChange {
        seq,
        doc_key: "item:1".into(),
        document: Some(SearchDocument {
            doc_key: "item:1".into(),
            kind: "item".into(),
            topic: Some("public".into()),
            classes: vec![],
            library: None,
            title: title.into(),
            body: String::new(),
            updated_at: "2026-01-01".into(),
        }),
    }
}
fn query(text: &str) -> RetrievalQuery {
    RetrievalQuery {
        text: text.into(),
        topic: None,
        allowed_topics: vec!["public".into()],
        classes: vec![],
        limit: 50,
        expand_graph: false,
        scope: SearchScope::All,
    }
}
#[test]
fn pinned_reader_survives_cutover_and_stale_writer_rebinds() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let feed = Feed(vec![change(1, "original")]);
    let knowledge = common::EmptyKnowledge;
    let sources = SearchSources {
        tasks: &feed,
        knowledge: &knowledge,
        memories: &[],
    };
    let mut publisher = SearchIndex::open(&path).unwrap();
    publisher.index(&sources).unwrap();
    let reader = SearchIndex::open(&path).unwrap();
    let mut stale_writer = SearchIndex::open(&path).unwrap();
    let old = reader.active_generation_path();
    publisher.reindex(&sources).unwrap();
    assert!(old.exists());
    assert_eq!(reader.retrieve(&query("original"), &[]).unwrap().len(), 1);
    let updates = Feed(vec![change(2, "updated")]);
    stale_writer
        .index(&SearchSources {
            tasks: &updates,
            knowledge: &knowledge,
            memories: &[],
        })
        .unwrap();
    assert_eq!(
        stale_writer.active_generation_path(),
        publisher.active_generation_path()
    );
    assert_eq!(
        stale_writer.retrieve(&query("updated"), &[]).unwrap().len(),
        1
    );
    drop(reader);
    publisher
        .reindex(&SearchSources {
            tasks: &updates,
            knowledge: &knowledge,
            memories: &[],
        })
        .unwrap();
    assert!(!old.exists());
}

#[test]
fn rebuilt_results_match_incremental_sources() {
    use noko_knowledge::KnowledgeStore;
    use noko_memory::store::{MemoryEntry, MemoryId, MemoryStore, SearchQuery};
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let clock = noko_clock::SystemClock;
    let memory_path = path.join("memory");
    let memory = MemoryStore::new(&memory_path, &clock);
    let id = MemoryId::new("shared").unwrap();
    let entry = MemoryEntry {
        workflow_id: "workflow".into(),
        data: serde_json::json!({"text":"needle literal"}),
    };
    memory.save(&id, &entry).unwrap();
    let (_knowledge_root, knowledge) = common::knowledge_store();
    knowledge
        .upsert_note(common::note("needle knowledge", Some("public")))
        .unwrap();
    let feed = Feed(vec![change(1, "needle task")]);
    let memories = [&memory];
    let sources = SearchSources {
        tasks: &feed,
        knowledge: &knowledge,
        memories: &memories,
    };
    let mut index = SearchIndex::open(&path).unwrap();
    index.index(&sources).unwrap();
    let mut before = index
        .retrieve(&query("needle"), &[])
        .unwrap()
        .into_iter()
        .map(|hit| hit.doc_key)
        .collect::<Vec<_>>();
    before.sort();
    let memory_before = index
        .search_memory(&memory, &id, &SearchQuery::new("needle"))
        .unwrap();
    let counts_before = index.status().unwrap().documents_by_kind;
    index.reindex(&sources).unwrap();
    let mut after = index
        .retrieve(&query("needle"), &[])
        .unwrap()
        .into_iter()
        .map(|hit| hit.doc_key)
        .collect::<Vec<_>>();
    after.sort();
    assert_eq!(before, after);
    assert_eq!(
        memory_before,
        index
            .search_memory(&memory, &id, &SearchQuery::new("needle"))
            .unwrap()
    );
    assert_eq!(counts_before, index.status().unwrap().documents_by_kind);
}
