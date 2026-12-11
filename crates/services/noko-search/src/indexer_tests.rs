#[path = "../tests/common/mod.rs"]
mod common;

struct Feed;
impl TaskChangeFeed for Feed {
    fn changes_since(&self, seq: u64) -> crate::Result<Vec<TaskChange>> {
        Ok(if seq == 0 {
            vec![TaskChange {
                seq: 1,
                doc_key: "item:1".into(),
                document: Some(SearchDocument {
                    doc_key: "item:1".into(),
                    kind: "item".into(),
                    topic: Some("alpha".into()),
                    classes: vec![],
                    library: None,
                    title: "Example".into(),
                    body: "Text".into(),
                    updated_at: "2026-01-01".into(),
                }),
            }]
        } else {
            vec![]
        })
    }
}
#[test]
fn watermark_advances_only_after_commit() {
    let root = tempfile::tempdir().unwrap();
    let mut index = SearchIndex::open(&root.path().canonicalize().unwrap()).unwrap();
    assert!(
        index
            .sync_with_commit(&Feed, &common::EmptyKnowledge, || Err(
                SearchError::Invalid("injected commit failure")
            ))
            .is_err()
    );
    assert_eq!(index.applied_seq("tasks").unwrap(), 0);
    index.sync(&Feed, &common::EmptyKnowledge).unwrap();
    assert_eq!(index.applied_seq("tasks").unwrap(), 1);
}
