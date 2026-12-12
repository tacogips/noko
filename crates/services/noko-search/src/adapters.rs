//! Adapters for the public task and knowledge store APIs.
use crate::{Result, SearchDocument, TaskChange, TaskChangeFeed};
use noko_knowledge::{KnowledgeStore, NoteId};
use noko_tasks::{TaskStore, WorkItemId, WorkItemKind};
use std::collections::{BTreeSet, HashMap};

/// Converts the transactional task feed into search updates.
pub struct StoreTaskChangeFeed<'a> {
    pub store: &'a dyn TaskStore,
}
impl TaskChangeFeed for StoreTaskChangeFeed<'_> {
    fn changes_since(&self, mut seq: u64) -> Result<Vec<TaskChange>> {
        // Phase 1: page the feed, validating every item row. Repeated changes to one
        // item only need the last row because the document is built from the item's
        // current state, so earlier rows would produce an identical document.
        let mut rows: Vec<(u64, uuid::Uuid)> = Vec::new();
        loop {
            let changes = self.store.changes_since(seq, 512)?;
            if changes.is_empty() {
                break;
            }
            for change in changes {
                seq = change.seq;
                if change.entity_kind != "item" {
                    continue;
                }
                let id = uuid::Uuid::parse_str(&change.entity_id)
                    .map_err(|_| crate::SearchError::Invalid("invalid task id"))?;
                rows.push((seq, id));
            }
        }
        let mut last_seq: HashMap<uuid::Uuid, u64> = HashMap::with_capacity(rows.len());
        for (seq, id) in &rows {
            last_seq.insert(*id, *seq);
        }
        // Phase 2: emit the surviving rows in seq order.
        let mut result = Vec::new();
        for (seq, id) in rows {
            if last_seq.get(&id) != Some(&seq) {
                continue;
            }
            let key = format!("item:{id}");
            let item_id = WorkItemId(id);
            let document = if let Some(item) = self.store.get_item(&item_id)? {
                let topic_item = if item.kind == WorkItemKind::Topic {
                    Some(item_id)
                } else {
                    self.store.primary_ancestor_topic(&item_id)?
                };
                let topic = match topic_item {
                    Some(id) => self.store.get_topic_config(&id)?.map(|id| id.to_string()),
                    None => None,
                };
                Some(SearchDocument {
                    doc_key: key.clone(),
                    kind: "item".into(),
                    topic,
                    classes: Vec::new(),
                    library: None,
                    title: item.title,
                    body: String::new(),
                    updated_at: item.updated_at.to_rfc3339(),
                })
            } else {
                None
            };
            result.push(TaskChange {
                seq,
                doc_key: key,
                document,
            });
        }
        Ok(result)
    }
}

/// Reads the current note and item-note graph through source-store APIs.
pub fn graph_edges(
    tasks: &dyn TaskStore,
    knowledge: &dyn KnowledgeStore,
) -> Result<Vec<(String, String)>> {
    let mut edges = BTreeSet::new();
    let mut seq = 0;
    loop {
        let changes = tasks.changes_since(seq, 512)?;
        if changes.is_empty() {
            break;
        }
        for change in changes {
            seq = change.seq;
            if change.entity_kind != "item" {
                continue;
            }
            let id = uuid::Uuid::parse_str(&change.entity_id)
                .map_err(|_| crate::SearchError::Invalid("invalid task id"))?;
            for target in tasks.list_note_links(&WorkItemId(id))? {
                edges.insert((format!("item:{id}"), format!("note:{target}")));
            }
        }
    }
    seq = 0;
    loop {
        let changes = knowledge.changes_since(seq, 512)?;
        if changes.is_empty() {
            break;
        }
        for change in changes {
            seq = change.seq;
            if change.entity_kind != "note" {
                continue;
            }
            let id = uuid::Uuid::parse_str(&change.entity_id)
                .map_err(|_| crate::SearchError::Invalid("invalid note id"))?;
            for link in knowledge.list_note_links(NoteId(id))? {
                edges.insert((
                    format!("note:{}", link.src.0),
                    format!("note:{}", link.dst.0),
                ));
            }
        }
    }
    Ok(edges.into_iter().collect())
}
