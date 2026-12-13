#![forbid(unsafe_code)]
//! Authorized text retrieval and reciprocal-rank fusion.

use std::collections::{BTreeMap, BTreeSet};

use tantivy::collector::TopDocs;
use tantivy::query::{AllQuery, BooleanQuery, Occur, Query, QueryParser, TermQuery};
use tantivy::schema::{Facet, IndexRecordOption, Value};
use tantivy::tokenizer::TokenStream;
use tantivy::{TantivyDocument, Term};

use crate::error::Result;
use crate::indexer::SearchIndex;
use crate::pagerank::personalized_pagerank;
use crate::schema::topic_facet;

/// Maximum lexical candidates and graph nodes considered per query.
const MAX_CANDIDATES: usize = 4096;
/// Reciprocal-rank-fusion damping constant.
const RRF_K: usize = 61;
/// Maximum number of hits returned per query.
const MAX_HITS: usize = 50;

/// Search scope.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum SearchScope {
    All,
    Knowledge,
    Tasks,
}

/// Retrieval request. Topicless documents are indexed under `owner:local` and
/// are visible only to scopes that include `owner:local`.
#[derive(Clone, Debug)]
pub struct RetrievalQuery {
    pub text: String,
    pub topic: Option<String>,
    pub allowed_topics: Vec<String>,
    pub classes: Vec<String>,
    pub limit: usize,
    pub expand_graph: bool,
    pub scope: SearchScope,
}

/// Search result with a deterministic reciprocal-rank fusion score.
#[derive(Clone, Debug, PartialEq)]
pub struct SearchHit {
    pub doc_key: String,
    pub score: f64,
}

fn facet_query(field: tantivy::schema::Field, facet: &Facet) -> Box<dyn Query> {
    Box::new(TermQuery::new(
        Term::from_facet(field, facet),
        IndexRecordOption::Basic,
    ))
}

impl SearchIndex {
    /// Retrieve using graph links read from the source stores.
    pub fn retrieve_from_stores(
        &self,
        query: &RetrievalQuery,
        tasks: &dyn noko_tasks::TaskStore,
        knowledge: &dyn noko_knowledge::KnowledgeStore,
    ) -> Result<Vec<SearchHit>> {
        let edges = if query.expand_graph {
            crate::adapters::graph_edges(tasks, knowledge)?
        } else {
            Vec::new()
        };
        self.retrieve(query, &edges)
    }

    /// Retrieve documents, filtering authorization in Tantivy before scoring.
    /// Graph edges are supplied by an adapter; both endpoints are restricted to
    /// the authorized indexed set before PageRank, as required by
    /// `TaskKnowledgeModel.unauthorized_doc_noninterference`.
    pub fn retrieve(
        &self,
        query: &RetrievalQuery,
        edges: &[(String, String)],
    ) -> Result<Vec<SearchHit>> {
        let permitted: BTreeSet<_> = query
            .allowed_topics
            .iter()
            .filter(|topic| {
                query
                    .topic
                    .as_ref()
                    .is_none_or(|requested| requested == *topic)
            })
            .collect();
        if permitted.is_empty() {
            return Ok(Vec::new());
        }
        let authorization = BooleanQuery::new(
            permitted
                .into_iter()
                .map(|topic| {
                    (
                        Occur::Should,
                        facet_query(self.fields.topic, &topic_facet(topic)),
                    )
                })
                .collect(),
        );
        let mut clauses: Vec<(Occur, Box<dyn Query>)> =
            vec![(Occur::Must, Box::new(authorization))];
        if !query.classes.is_empty() {
            let class = BooleanQuery::new(
                query
                    .classes
                    .iter()
                    .map(|class| {
                        (
                            Occur::Should,
                            facet_query(
                                self.fields.class,
                                &Facet::from_path(["class", class.as_str()]),
                            ),
                        )
                    })
                    .collect(),
            );
            clauses.push((Occur::Must, Box::new(class)));
        }
        let kinds: &[&str] = match query.scope {
            SearchScope::All => &["item", "note"],
            SearchScope::Knowledge => &["note"],
            SearchScope::Tasks => &["item"],
        };
        let kind_query = BooleanQuery::new(
            kinds
                .iter()
                .map(|kind| {
                    (
                        Occur::Should,
                        Box::new(TermQuery::new(
                            Term::from_field_text(self.fields.kind, kind),
                            IndexRecordOption::Basic,
                        )) as Box<dyn Query>,
                    )
                })
                .collect(),
        );
        clauses.push((Occur::Must, Box::new(kind_query)));
        let searcher = self.reader.searcher();
        let authorized_query = BooleanQuery::new(clauses);
        let text_query: Box<dyn Query> = if query.text.trim().is_empty() {
            Box::new(AllQuery)
        } else {
            QueryParser::for_index(&self.index, vec![self.fields.title, self.fields.body])
                .parse_query_lenient(&query.text)
                .0
        };
        let clauses: Vec<(Occur, Box<dyn Query>)> = vec![
            (Occur::Must, Box::new(authorized_query.clone())),
            (Occur::Must, text_query),
        ];
        let found = searcher.search(
            &BooleanQuery::new(clauses),
            &crate::candidates::Candidates {
                key_field: self.fields.doc_key,
                limit: MAX_CANDIDATES,
            },
        )?;
        // Compute ranking from each authorized document only. Tantivy BM25's
        // global corpus statistics would otherwise let unauthorized documents
        // affect authorized result ordering.
        let mut analyzer =
            self.index
                .tokenizers()
                .get("noko_text")
                .ok_or(crate::error::SearchError::Invalid(
                    "missing search analyzer",
                ))?;
        let mut query_stream = analyzer.token_stream(&query.text);
        let mut terms = BTreeSet::new();
        while query_stream.advance() {
            terms.insert(query_stream.token().text.clone());
        }
        drop(query_stream);
        let mut lexical = Vec::new();
        for addr in found {
            let doc: TantivyDocument = searcher.doc(addr)?;
            if let Some(key) = doc
                .get_first(self.fields.doc_key)
                .and_then(|value| value.as_str())
            {
                let mut score = 0usize;
                for (field, weight) in [(self.fields.title, 2usize), (self.fields.body, 1)] {
                    if let Some(text) = doc.get_first(field).and_then(|value| value.as_str()) {
                        let mut stream = analyzer.token_stream(text);
                        while stream.advance() {
                            if terms.contains(&stream.token().text) {
                                score += weight;
                            }
                        }
                    }
                }
                lexical.push((key.to_owned(), score));
            }
        }
        lexical.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
        lexical.truncate(MAX_CANDIDATES);
        let mut fused: BTreeMap<String, f64> = BTreeMap::new();
        for (rank, (key, _)) in lexical.iter().enumerate() {
            *fused.entry(key.clone()).or_default() += 1.0 / (RRF_K + rank) as f64;
        }
        if query.expand_graph && !lexical.is_empty() {
            // The authorized key set is only needed for graph expansion.
            let max_docs = (searcher.num_docs() as usize).max(1);
            let authorized_docs = searcher.search(
                &authorized_query,
                &TopDocs::with_limit(max_docs).order_by_score(),
            )?;
            let mut authorized = BTreeSet::new();
            for (_, addr) in authorized_docs {
                let doc: TantivyDocument = searcher.doc(addr)?;
                if let Some(key) = doc
                    .get_first(self.fields.doc_key)
                    .and_then(|value| value.as_str())
                {
                    authorized.insert(key.to_owned());
                }
            }
            // Keep lexical seeds in the authorized graph before filling remaining slots.
            let mut graph_nodes: BTreeSet<String> =
                lexical.iter().map(|(key, _)| key.clone()).collect();
            for key in authorized {
                if graph_nodes.len() >= MAX_CANDIDATES {
                    break;
                }
                graph_nodes.insert(key);
            }
            let seeds: Vec<_> = lexical.iter().map(|(key, _)| key.clone()).collect();
            let mut graph: Vec<_> = personalized_pagerank(&graph_nodes, edges, &seeds, 2)
                .into_iter()
                .collect();
            graph.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
            for (rank, (key, _)) in graph.into_iter().enumerate() {
                *fused.entry(key).or_default() += 1.0 / (RRF_K + rank) as f64;
            }
        }
        let mut hits: Vec<_> = fused
            .into_iter()
            .map(|(doc_key, score)| SearchHit { doc_key, score })
            .collect();
        hits.sort_by(|a, b| {
            b.score
                .total_cmp(&a.score)
                .then_with(|| a.doc_key.cmp(&b.doc_key))
        });
        hits.truncate(query.limit.clamp(1, MAX_HITS));
        Ok(hits)
    }
}
