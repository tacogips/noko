mod common;

use common::knowledge_store;
use noko_knowledge::KnowledgeStore;
use noko_search::{
    SearchDocument, SearchIndex, TaskChange, TaskChangeFeed,
    retrieve::{RetrievalQuery, SearchScope},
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

fn fixture(docs: &[(&str, &str, &str, &str)]) -> (tempfile::TempDir, SearchIndex) {
    let dir = tempfile::tempdir().unwrap();
    let mut search = SearchIndex::open(&dir.path().canonicalize().unwrap()).unwrap();
    let (_knowledge_dir, knowledge) = knowledge_store();
    let mut changes = Vec::new();
    for &(key, kind, topic, text) in docs {
        if kind == "note" {
            knowledge
                .upsert_note(common::note(text, Some(topic)))
                .unwrap();
        } else {
            let document = SearchDocument {
                doc_key: key.into(),
                kind: kind.into(),
                topic: Some(topic.into()),
                classes: vec![],
                library: None,
                title: text.into(),
                body: String::new(),
                updated_at: "2026-01-01".into(),
            };
            changes.push(TaskChange {
                seq: changes.len() as u64 + 1,
                doc_key: key.into(),
                document: Some(document),
            });
        }
    }
    search.sync(&Feed(changes), &knowledge).unwrap();
    (dir, search)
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
fn unauthorized_topic_never_ranked() {
    let (_dir, search) = fixture(&[
        ("item:1", "item", "public", "alpha"),
        ("item:2", "item", "secret", "alpha alpha"),
    ]);
    let hits = search.retrieve(&query("alpha"), &[]).unwrap();
    assert_eq!(
        hits.iter().map(|h| h.doc_key.as_str()).collect::<Vec<_>>(),
        ["item:1"]
    );
}
#[test]
fn authorized_match_survives_more_than_4096_unauthorized_matches() {
    let keys: Vec<_> = (0..4200).map(|i| format!("item:secret:{i}")).collect();
    let mut docs: Vec<_> = keys
        .iter()
        .map(|key| (key.as_str(), "item", "secret", "alpha alpha alpha"))
        .collect();
    docs.push(("item:public", "item", "public", "alpha"));
    let (_dir, search) = fixture(&docs);
    let hits = search.retrieve(&query("alpha"), &[]).unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].doc_key, "item:public");
}

#[test]
fn pagerank_stays_in_authorized_subgraph() {
    let (_dir, search) = fixture(&[
        ("item:a", "item", "public", "alpha"),
        ("item:b", "item", "public", "other"),
        ("item:c", "item", "secret", "other"),
    ]);
    let mut q = query("alpha");
    q.expand_graph = true;
    let good = vec![("item:a".into(), "item:b".into())];
    let mut polluted = good.clone();
    polluted.push(("item:a".into(), "item:c".into()));
    assert_eq!(
        search.retrieve(&q, &good).unwrap(),
        search.retrieve(&q, &polluted).unwrap()
    );
    assert!(
        search
            .retrieve(&q, &good)
            .unwrap()
            .iter()
            .any(|h| h.doc_key == "item:b")
    );
}
#[test]
fn limit_clamped() {
    let docs: Vec<_> = (0..55).map(|i| format!("item:{i}")).collect();
    let inputs: Vec<_> = docs
        .iter()
        .map(|key| (key.as_str(), "item", "public", "alpha"))
        .collect();
    let (_dir, search) = fixture(&inputs);
    let mut q = query("alpha");
    q.limit = 0;
    assert_eq!(search.retrieve(&q, &[]).unwrap().len(), 1);
    q.limit = usize::MAX;
    assert_eq!(search.retrieve(&q, &[]).unwrap().len(), 50);
}
#[test]
fn cjk_bigram_matches_japanese() {
    let (_dir, search) = fixture(&[("item:a", "item", "public", "東京都")]);
    assert_eq!(
        search.retrieve(&query("東京"), &[]).unwrap()[0].doc_key,
        "item:a"
    );
}
#[test]
fn deterministic_ties() {
    let (_dir, search) = fixture(&[
        ("item:z", "item", "public", "alpha"),
        ("item:a", "item", "public", "alpha"),
    ]);
    let hits = search.retrieve(&query("alpha"), &[]).unwrap();
    assert_eq!(
        hits.iter().map(|h| h.doc_key.as_str()).collect::<Vec<_>>(),
        ["item:a", "item:z"]
    );
}
#[test]
fn scope_tasks_only() {
    let (_dir, search) = fixture(&[
        ("note:a", "note", "public", "alpha"),
        ("item:a", "item", "public", "alpha"),
    ]);
    let mut q = query("alpha");
    q.scope = SearchScope::Tasks;
    assert_eq!(
        search
            .retrieve(&q, &[])
            .unwrap()
            .iter()
            .map(|h| h.doc_key.as_str())
            .collect::<Vec<_>>(),
        ["item:a"]
    );
}

#[test]
fn malformed_query_is_lenient() {
    let (_dir, search) = fixture(&[("item:a", "item", "public", "alpha")]);
    for text in ["alpha:", "(alpha", "alpha AND ("] {
        assert!(search.retrieve(&query(text), &[]).is_ok(), "{text}");
    }
    let hits = search.retrieve(&query("(alpha"), &[]).unwrap();
    assert_eq!(hits.first().map(|hit| hit.doc_key.as_str()), Some("item:a"));
}

#[test]
fn analyzer_handles_scripts_and_passthrough() {
    use tantivy::tokenizer::TokenStream;
    fn tokens(text: &str) -> Vec<String> {
        let mut analyzer = noko_search::analyzer::analyzer();
        let mut stream = analyzer.token_stream(text);
        let mut result = Vec::new();
        while stream.advance() {
            result.push(stream.token().text.clone());
        }
        result
    }
    assert_eq!(tokens("カタカナ"), ["カタ", "タカ", "カナ"]);
    assert_eq!(tokens("한국어"), ["한국", "국어"]);
    assert_eq!(tokens("東京ABC大阪"), ["東京", "abc", "大阪"]);
    assert_eq!(tokens("Hello world"), ["hello", "world"]);
}

#[test]
fn pagerank_caps_authorized_matches_before_unauthorized_noise() {
    let authorized: Vec<_> = (0..4200).map(|i| format!("item:public:{i:04}")).collect();
    let unauthorized: Vec<_> = (0..100).map(|i| format!("item:secret:{i:04}")).collect();
    let mut docs: Vec<_> = authorized
        .iter()
        .map(|key| (key.as_str(), "item", "public", "alpha"))
        .collect();
    docs.extend(
        unauthorized
            .iter()
            .map(|key| (key.as_str(), "item", "secret", "alpha alpha alpha")),
    );
    let (_dir, search) = fixture(&docs);
    let mut q = query("alpha");
    q.expand_graph = true;
    // A ring gives every candidate a neighbor, keeping this large regression
    // focused on authorization rather than quadratic dangling-node handling.
    let edges: Vec<_> = authorized
        .iter()
        .enumerate()
        .map(|(i, key)| (key.clone(), authorized[(i + 1) % authorized.len()].clone()))
        .collect();
    let clean = search.retrieve(&q, &edges).unwrap();
    let mut polluted = edges;
    polluted.extend(
        unauthorized
            .iter()
            .map(|key| (authorized[0].clone(), key.clone())),
    );
    assert_eq!(clean, search.retrieve(&q, &polluted).unwrap());
    assert_eq!(clean.len(), 50);
    assert!(
        clean
            .iter()
            .all(|hit| hit.doc_key.starts_with("item:public:"))
    );
}

fn keys(hits: &[noko_search::retrieve::SearchHit]) -> Vec<&str> {
    hits.iter().map(|h| h.doc_key.as_str()).collect()
}

#[test]
fn expand_graph_toggle_keeps_lexical_hits_and_adds_authorized_neighbors() {
    let (_dir, search) = fixture(&[
        ("item:a", "item", "public", "alpha"),
        ("item:b", "item", "public", "other"),
        ("item:c", "item", "public", "alpha alpha"),
        ("item:d", "item", "secret", "other"),
    ]);
    let edges = vec![
        ("item:a".to_string(), "item:b".to_string()),
        ("item:a".to_string(), "item:d".to_string()),
    ];
    let mut q = query("alpha");
    // Without graph expansion the hits are the lexical matches only, and the
    // edge list is irrelevant.
    let plain = search.retrieve(&q, &edges).unwrap();
    assert_eq!(keys(&plain), ["item:c", "item:a"]);
    assert_eq!(plain, search.retrieve(&q, &[]).unwrap());
    // Reciprocal-rank fusion scores for the two lexical hits.
    assert_eq!(plain[0].score, 1.0 / 61.0);
    assert_eq!(plain[1].score, 1.0 / 62.0);

    q.expand_graph = true;
    let expanded = search.retrieve(&q, &edges).unwrap();
    // The unauthorized neighbor never appears; the authorized neighbor does.
    assert!(keys(&expanded).contains(&"item:b"));
    assert!(!keys(&expanded).contains(&"item:d"));
    // Lexical hits are all kept and expansion only adds score.
    for hit in &plain {
        let boosted = expanded.iter().find(|h| h.doc_key == hit.doc_key).unwrap();
        assert!(boosted.score > hit.score);
    }
    assert_eq!(expanded, search.retrieve(&q, &edges).unwrap());
    // No lexical match: expansion has no seeds and yields nothing.
    let mut none = query("zzzz");
    none.expand_graph = true;
    assert!(search.retrieve(&none, &edges).unwrap().is_empty());
}
