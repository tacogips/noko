#![forbid(unsafe_code)]
mod common;
use noko_search::{
    OpenState, RebuildReason, SearchDocument, SearchIndex, SearchSources, TaskChange,
    TaskChangeFeed,
};

struct Feed(Vec<TaskChange>);
impl TaskChangeFeed for Feed {
    fn changes_since(&self, seq: u64) -> noko_search::Result<Vec<TaskChange>> {
        Ok(self
            .0
            .iter()
            .filter(|change| change.seq > seq)
            .cloned()
            .collect())
    }
}
fn upsert(seq: u64, key: &str) -> TaskChange {
    TaskChange {
        seq,
        doc_key: key.into(),
        document: Some(SearchDocument {
            doc_key: key.into(),
            kind: "item".into(),
            topic: None,
            classes: vec![],
            library: None,
            title: "test".into(),
            body: String::new(),
            updated_at: String::new(),
        }),
    }
}
fn delete(seq: u64, key: &str) -> TaskChange {
    TaskChange {
        seq,
        doc_key: key.into(),
        document: None,
    }
}
fn apply(index: &mut SearchIndex, feed: &Feed) -> noko_search::IndexReport {
    index
        .index(&SearchSources {
            tasks: feed,
            knowledge: &common::EmptyKnowledge,
            memories: &[],
        })
        .unwrap()
}
#[test]
fn ordered_upsert_then_tombstone_reports_both() {
    let temp = tempfile::tempdir().unwrap();
    let mut index = SearchIndex::open(&temp.path().canonicalize().unwrap()).unwrap();
    assert_eq!(index.open_state(), OpenState::Initialized);
    let report = apply(
        &mut index,
        &Feed(vec![upsert(1, "item:a"), delete(2, "item:a")]),
    );
    assert_eq!((report.documents_indexed, report.documents_deleted), (1, 1));
    assert_eq!(report.rebuild_reason, Some(RebuildReason::Initialized));
    assert_eq!(index.status().unwrap().document_count, 0);
    assert_eq!(apply(&mut index, &Feed(vec![])).rebuild_reason, None);
}
#[test]
fn duplicate_tombstone_counts_only_live_documents() {
    let temp = tempfile::tempdir().unwrap();
    let mut index = SearchIndex::open(&temp.path().canonicalize().unwrap()).unwrap();
    apply(
        &mut index,
        &Feed(vec![upsert(1, "item:a"), upsert(2, "item:b")]),
    );
    assert_eq!(
        apply(&mut index, &Feed(vec![delete(3, "item:a")])).documents_deleted,
        1
    );
    assert_eq!(
        apply(&mut index, &Feed(vec![delete(4, "item:a")])).documents_deleted,
        0
    );
}
#[test]
fn peer_handle_reloads_before_counting_deletion() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let mut first = SearchIndex::open(&path).unwrap();
    let mut second = SearchIndex::open(&path).unwrap();
    assert_eq!(second.open_state(), OpenState::Existing);
    apply(&mut first, &Feed(vec![upsert(1, "item:c")]));
    assert_eq!(
        apply(&mut second, &Feed(vec![delete(2, "item:c")])).documents_deleted,
        1
    );
}

#[test]
fn recovery_and_explicit_reindex_report_reasons() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let mut original = SearchIndex::open(&path).unwrap();
    let feed = Feed(vec![upsert(1, "item:a")]);
    apply(&mut original, &feed);
    let meta = original.active_generation_path().join("meta.json");
    drop(original);
    std::fs::write(meta, b"corrupt").unwrap();
    let mut recovered = SearchIndex::open(&path).unwrap();
    assert_eq!(recovered.open_state(), OpenState::Recovered);
    assert_eq!(
        apply(&mut recovered, &feed).rebuild_reason,
        Some(RebuildReason::Recovered)
    );
    assert_eq!(apply(&mut recovered, &Feed(vec![])).rebuild_reason, None);
    let report = recovered
        .reindex(&SearchSources {
            tasks: &feed,
            knowledge: &common::EmptyKnowledge,
            memories: &[],
        })
        .unwrap();
    assert_eq!(report.rebuild_reason, Some(RebuildReason::ExplicitReindex));
    assert_eq!(apply(&mut recovered, &Feed(vec![])).rebuild_reason, None);
}
